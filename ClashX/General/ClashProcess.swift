//
//  ClashProcess.swift
//  ClashX
//
//  Copyright © 2024 west2online. All rights reserved.
//

import Cocoa
import Subprocess

@MainActor
protocol ClashProcessDelegate: AnyObject {
	func clashProcess(_ process: ClashProcess, retryAfterLaunchPathError message: String) async -> Bool
	func clashProcess(_ process: ClashProcess, didStartWith server: MetaServer) async
	func clashProcessDidUpdateConfig(_ process: ClashProcess) async
	func clashProcess(_ process: ClashProcess, didFailToStartWith error: Error) async
}

enum StartMetaError: Error {
	case configMissing
	case remoteConfigMissing
	case startMetaFailed(String)
	case helperNotFound
	case pushConfigFailed(String)
	case launchPathMissing
}


actor ClashProcess {
	
	enum CoreState {
		case stopped, checkingLaunchPath, checkingHelper, preparingConfig, starting, running
	}

	static let metaCoreMd5 = "WOSHIZIDONGSHENGCHENGDEA"
	private static let metaProcessLabel = "com.metacubex.ClashX.ProxyConfigHelper.meta"

	struct MetaLaunchdStatus {
		var pid: Int?
		var lastExitCode: String?
		var lastTerminatingSignal: String?

		var isRunning: Bool {
			(pid ?? 0) > 0
		}
        var hasConfirmedExit: Bool {
            !isRunning && (
                (lastExitCode.map { $0 != "(never exited)" && !$0.isEmpty } ?? false) ||
                (lastTerminatingSignal.map { !$0.isEmpty } ?? false)
            )
        }
	}

	static func metaLaunchdStatus() async -> MetaLaunchdStatus? {
		for attempt in 1...2 {
			let result = try? await run(
				.name("launchctl"),
				arguments: ["print", "system/\(metaProcessLabel)"],
				output: .string(limit: 65536),
				error: .string(limit: 65536)
			)

			guard let result else {
				Logger.log("metaLaunchdStatus: launchctl print attempt \(attempt) failed", level: .info)
				if attempt == 1 {
					try? await Task.sleep(seconds: 0.3)
				}
				continue
			}

			if let output = result.standardOutput, !output.isEmpty {
				return Self.parseMetaLaunchdStatus(from: output)
			}

			let errorOutput = result.standardError ?? ""
			let stderr = errorOutput.isEmpty ? "(empty)" : errorOutput.trimmingCharacters(in: .whitespacesAndNewlines)
			Logger.log("metaLaunchdStatus: launchctl print attempt \(attempt) returned empty output, stderr: \(stderr)", level: .info)

			if attempt == 1 {
				try? await Task.sleep(seconds: 0.3)
			}
		}
		return nil
	}

	private static func parseMetaLaunchdStatus(from output: String) -> MetaLaunchdStatus {
		func value(for key: String) -> String? {
			output.split(separator: "\n")
				.first { $0.trimmingCharacters(in: .whitespaces).hasPrefix(key) }
				.flatMap { $0.split(separator: "=").last }
				.map { $0.trimmingCharacters(in: .whitespaces) }
		}

		return MetaLaunchdStatus(
			pid: value(for: "pid =").flatMap(Int.init),
			lastExitCode: value(for: "last exit code ="),
			lastTerminatingSignal: value(for: "last terminating signal =")
		)
	}
	
	
	private var coreState: CoreState = .stopped
	private weak var delegate: (any ClashProcessDelegate)?
	private var startTask: Task<Void, Never>?
    private var terminationRequested = false
    private var lastNetworkRecoveryAttempt: TimeInterval?

    private static func resolveLaunchPath(md5: String, source: CoreSource = .selection) -> (path: String?, err: String?) {
		Logger.log("Get launchPath")
		
        guard let corePath = Paths.defaultCorePath() else {
			return (nil, "Paths error")
		}
		
        if let url = source.verifiedURL {
            return (url.path, nil)
        }
		
		// Only replace the cached binary when the embedded version differs.
		// A matching file must keep its inode and permissions across launches.
        if !validateDefaultCore(md5) {
            if let message = unzipMetaCore() {
                return (nil, message)
            }
            guard validateDefaultCore(md5) else {
                Logger.log("Failure to verify the internal Meta Core.")
                return (nil, "Failure to verify the internal Meta Core.\nDo NOT replace core file in the resources folder.")
            }
        }
        guard ensureCoreExecutable(corePath.path) else {
            return (nil, "Unable to make the internal Meta Core executable.")
        }

        guard let version = verifyCoreFile(corePath.path) else {
            return (nil, "The internal Meta Core did not pass its version check.")
        }
        Logger.log("version: \(version.version)")
        return (corePath.path, nil)
	}
	
	
// MARK: start core
	
    private var appliedConfig = false

    func switchCore(to source: CoreSource) async throws {
        if let startTask { await startTask.value }
        guard !terminationRequested, let delegate else { throw CancellationError() }
        UserDefaults.standard.set(source.rawValue, forKey: CoreSource.key)
        coreState = .stopped
        await startIfNeeded(delegate: delegate)
        guard !terminationRequested else { throw CancellationError() }
        if !appliedConfig, coreState == .running, CoreSource.selection.url != nil {
            // A binary can start successfully but reject the active profile.
            await CoreSource.revert()
            coreState = .stopped
            await startIfNeeded(delegate: delegate)
        }
        guard appliedConfig else { throw StartMetaError.launchPathMissing }
    }

    func prepareForTermination() {
        terminationRequested = true
        startTask?.cancel()
    }

	func startIfNeeded(delegate: any ClashProcessDelegate, automaticRecovery: Bool = false) async {
        guard !terminationRequested, coreState != .running else { return }
		self.delegate = delegate

		if let startTask {
			await startTask.value
			return
		}

		let task = Task {
			await MainActor.run {
				ConfigManager.shared.kernelState = .starting
			}
			await self.runStartSequence(automaticRecovery: automaticRecovery)
		}
		startTask = task
		await task.value
	}

    func hasUsableProfile() -> Bool { appliedConfig }

    func markProfileApplied() {
        if coreState == .running { appliedConfig = true }
    }

    /// A cached actor state of .running is not proof that launchd still has
    /// the process. Only recover a confirmed exit, never interrupt a live core
    /// merely because a socket or HTTP request temporarily failed.
    func recoverExitedAfterNetworkChange(delegate: any ClashProcessDelegate,
                                         expectedProfile: String,
                                         previousTunActive: Bool, revision: UInt64) async -> Bool {
        guard !terminationRequested, startTask == nil, coreState == .running else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        if let lastNetworkRecoveryAttempt, now - lastNetworkRecoveryAttempt < 60 { return false }

        guard let status = await Self.metaLaunchdStatus(), status.hasConfirmedExit else { return false }

        let permitted = await MainActor.run {
            ExitManager.shared.quitState == .idle &&
                RemoteControlManager.selectConfig == nil &&
                ConfigManager.selectConfigName == expectedProfile &&
                !ConfigReloadManager.shared.hasPendingConfigOperation &&
                AppDelegate.shared.isRecoveringNetwork &&
                !ProxyManager.shared.isUserProxyChangeInFlight &&
                ProxyManager.shared.userActionRevision == revision &&
                ProxyManager.shared.wantsNetworkRecovery(previousTunActive: previousTunActive)
        }
        guard permitted, !terminationRequested, startTask == nil, coreState == .running else { return false }
        lastNetworkRecoveryAttempt = now
        coreState = .stopped
        Logger.log("Network recovery: restarting confirmed exited Mihomo core", level: .warning)
        await startIfNeeded(delegate: delegate, automaticRecovery: true)
        return !terminationRequested && appliedConfig && coreState == .running
    }

	private func runStartSequence(automaticRecovery: Bool) async {
        appliedConfig = false
		defer {
			startTask = nil
		}

        guard let launchPath = await resolveLaunchPathWithRetry(automaticRecovery: automaticRecovery) else { return }

		var didStartCore = false

		do {
            try Task.checkCancellation()
			try await checkHelperVersion()
            try Task.checkCancellation()
			coreState = .preparingConfig
            if try await PrivilegedHelperManager.shared.request(ProxyConfigHelperMessages.TerminateExistingMeta()) {
                try? await Task.sleep(seconds: 1)
            }
            
			await MainActor.run {
				ConfigManager.shared.kernelState = .preparingConfig
			}
            try Task.checkCancellation()
			try await prepareConfigFile()
            try Task.checkCancellation()
			let config = try await generateInitConfig(automaticRecovery: automaticRecovery)
			coreState = .starting
			await MainActor.run {
				ConfigManager.shared.kernelState = .starting
			}
            let res: MetaServer
            do {
                res = try await startMeta(config, launchPath: launchPath)
            } catch StartMetaError.startMetaFailed(let reason) where launchPath != Paths.defaultCorePath()?.path {
                try Task.checkCancellation()
                Logger.log("Core launch failed: \(reason)", level: .error)
                await CoreSource.revert()
                guard let fallback = Self.resolveLaunchPath(md5: Self.metaCoreMd5, source: .embedded).path else {
                    throw StartMetaError.startMetaFailed(reason)
                }
                res = try await startMeta(config, launchPath: fallback)
            }
            try Task.checkCancellation()
			didStartCore = true
			coreState = .running
			await MainActor.run {
				ConfigManager.shared.kernelState = .running
			}

			if res.log != "" {
				Logger.log("""
\n########  Clash Meta Start Log  #########
\(res.log)
########  END  #########
""", level: .info)
			}

			await delegate?.clashProcess(self, didStartWith: res)
            try Task.checkCancellation()
            let recoveryRevision: UInt64?
            if automaticRecovery {
                // The minimal recovery config rejects requests until this
                // profile is installed. Do not activate a profile after the
                // user switched controller or entered a suspended SSID.
                let permitted = await RemoteControlManager.selectConfig == nil
                let suspended = await SSIDSuspendTool.shared.shouldSuspend()
                let intent = await MainActor.run {
                    (ProxyManager.shared.isUserProxyChangeInFlight, ProxyManager.shared.userActionRevision)
                }
                guard permitted, !suspended, !intent.0 else {
                    throw StartMetaError.pushConfigFailed("Automatic recovery deferred while network or proxy state is changing.")
                }
                recoveryRevision = intent.1
            } else {
                recoveryRevision = nil
            }
            try await pushInitConfig(recoveryRevision: recoveryRevision)
            appliedConfig = true
			Logger.log("Init config file success.")
		} catch {
            guard !Task.isCancelled else { return }
			await handleStartError(error, didStartCore: didStartCore)
		}
	}

    private func resolveLaunchPathWithRetry(automaticRecovery: Bool) async -> String? {
        while !Task.isCancelled {
            coreState = .checkingLaunchPath
            await MainActor.run { ConfigManager.shared.kernelState = .checkingLaunchPath }
            guard !Task.isCancelled else { return nil }

            let result = Self.resolveLaunchPath(md5: Self.metaCoreMd5)
            if let path = result.path {
                if CoreSource.selection != .embedded, path == Paths.defaultCorePath()?.path {
                    await CoreSource.revert()
                }
                return path
            }

            coreState = .stopped
            await MainActor.run { ConfigManager.shared.kernelState = .failedToStart }
            let message = result.err ?? "Load internal Meta Core failed."
            if automaticRecovery {
                await delegate?.clashProcess(self, didFailToStartWith: StartMetaError.startMetaFailed(message))
                return nil
            }
            guard await delegate?.clashProcess(self, retryAfterLaunchPathError: message) == true else {
                return nil
            }
        }
        return nil
    }

	private func handleStartError(_ error: Error, didStartCore: Bool) async {
		Logger.log("\(error)", level: .error)
		coreState = didStartCore ? .running : .stopped
		await MainActor.run {
			ConfigManager.shared.kernelState = didStartCore ? .running : .failedToStart
		}
		await delegate?.clashProcess(self, didFailToStartWith: error)
	}

	private func checkHelperVersion() async throws {
		coreState = .checkingHelper
		await MainActor.run {
			ConfigManager.shared.kernelState = .checkingHelper
		}

		let version: String
		do {
			version = try await PrivilegedHelperManager.shared.request(ProxyConfigHelperMessages.GetVersion())
		} catch {
			Logger.log("Helper, check status failed, will try again")
			throw StartMetaError.helperNotFound
		}

		Logger.log("Helper, check status success \(version)")
	}
	
	private func prepareConfigFile() async throws {
        let configName = ConfigManager.savedConfigName
        guard let path = await ApiRequest.findConfigPath(configName: configName) else {
            throw StartMetaError.startMetaFailed(ConfigOverride.ComposeError.locationUnavailable.localizedDescription)
        }

        func profileIsPresentAndReadable(at path: String) throws -> Bool {
            do {
                try ConfigOverride.checkConfigReadable(at: URL(fileURLWithPath: path))
                return true
            } catch ConfigOverride.ComposeError.missing {
                return false
            } catch {
                // Permission and read errors aren't repaired by fetching a subscription.
                // The classified error uses a fixed message without the profile path.
                throw StartMetaError.startMetaFailed(error.localizedDescription)
            }
        }

        if try profileIsPresentAndReadable(at: path) {
            ConfigManager.useTemporaryConfig(nil, whileSavedNameIs: configName)
            return
        }

        Logger.log("Selected configuration missing")
        if let config = RemoteConfigManager.shared.configs.first(where: { $0.name == configName }) {
            if let error = await RemoteConfigManager.updateConfig(config: config) {
                Logger.log("Download remote config failed, \(error)")
                throw StartMetaError.remoteConfigMissing
            }
            guard try profileIsPresentAndReadable(at: path) else {
                throw StartMetaError.remoteConfigMissing
            }
            ConfigManager.useTemporaryConfig(nil, whileSavedNameIs: configName)
            return
        }

        Logger.log("Using the default configuration for this session")
        if !ICloudManager.shared.useICloudRelay.value {
            await ConfigFileManager.copySampleConfigIfNeed()
        }
        guard let fallbackPath = await ApiRequest.findConfigPath(configName: "config") else {
            throw StartMetaError.startMetaFailed(ConfigOverride.ComposeError.locationUnavailable.localizedDescription)
        }
        guard try profileIsPresentAndReadable(at: fallbackPath) else {
            throw StartMetaError.configMissing
        }
        ConfigManager.useTemporaryConfig("config", whileSavedNameIs: configName)
    }

	private func generateInitConfig(automaticRecovery: Bool) async throws -> ClashMetaConfig.Config {
		let paths = try await safePaths()
		var config = await ClashMetaConfig.generateInitConfig()
        // Existing system proxy listeners may still point at the old port
        // while the replacement core starts. Never forward unmatched traffic
        // directly during this minimal-config recovery window.
        if automaticRecovery { config.rules.append("MATCH,REJECT") }
		config.safePaths = paths.joined(separator: ":")
		let occupied = Set((await usedPorts() ?? "").split(separator: ",").compactMap { Int($0) })
        let listenerPorts = Settings.proxyListenerPorts
        let configuredPort = listenerPorts == nil ? Settings.sessionProxyPort : nil
        if let listenerPorts {
            if let conflicting = occupied.intersection(listenerPorts.enabledPorts).min() {
                let format = NSLocalizedString(
                    "Proxy port %d is in use. Choose another port in the dashboard.",
                    comment: ""
                )
                throw StartMetaError.startMetaFailed(String(format: format, conflicting))
            }
            config.applyProxyListenerPorts(listenerPorts)
        }
        if let configuredPort {
            if occupied.contains(configuredPort) {
                let format = NSLocalizedString(
                    "Proxy port %d is in use. Choose another port in Settings or enter 0 to follow the profile.",
                    comment: ""
                )
                throw StartMetaError.startMetaFailed(String(format: format, configuredPort))
            }
            config.applyProxyPortOverride(configuredPort)
        }
        config.updatePorts(occupied, fixedMixedPort: configuredPort, fixedListenerPorts: listenerPorts)
		return config
	}
    
	private func safePaths() async throws -> [String] {
		guard let resourcePath = Bundle.main.resourcePath else {
			throw StartMetaError.startMetaFailed("resourcePath")
		}

		var paths = [resourcePath + "/dashboard", Paths.cacheConfigs()]
		guard ICloudManager.shared.useICloudRelay.value else {
			return paths
		}

		if let path = await iCloudURL()?.path {
			paths.append(path)
		}

		return paths
    }

	private func startMeta(_ config: ClashMetaConfig.Config, launchPath: String) async throws -> MetaServer {
		Logger.log("Trying start meta core")

		let confJSON = MetaServer(
			externalController: config.externalController,
			secret: config.secret ?? "",
			safePaths: config.safePaths ?? "",
			sessionId: Logger.shared.sessionId
		).jsonString()

        try Task.checkCancellation()
		let response: String?
		do {
			response = try await PrivilegedHelperManager.shared.request(
				ProxyConfigHelperMessages.StartMeta(path: launchPath,
				                                   confPath: kConfigFolderPath,
				                                   confFilePath: config.path,
				                                   confJSON: confJSON),
                // Let the helper return its 30-second readiness result.
                timeout: 40
			)
		} catch {
			Logger.log("helperNotFound, startMeta failed", level: .error)
			throw StartMetaError.helperNotFound
		}

		guard let response else {
			throw StartMetaError.startMetaFailed("unknown error")
		}

		guard let jsonData = response.data(using: .utf8),
			  let res = try? JSONDecoder().decode(MetaServer.self, from: jsonData) else {
			throw StartMetaError.startMetaFailed(response)
		}

		return res
	}

	private func pushInitConfig(recoveryRevision: UInt64? = nil) async throws {
		ClashProxy.cleanCache()
		let configName = ConfigManager.selectConfigName
		Logger.log("Push init config file: \(configName)")

		let composedPath: String
		do {
			composedPath = try await ConfigOverride.shared.composeConfig(configName: configName)
		} catch is CancellationError {
			throw CancellationError()
		} catch {
			throw StartMetaError.pushConfigFailed(error.localizedDescription)
		}

        if let recoveryRevision {
            let suspended = await SSIDSuspendTool.shared.shouldSuspend()
            let permitted = await MainActor.run {
                !ProxyManager.shared.isUserProxyChangeInFlight &&
                    ProxyManager.shared.userActionRevision == recoveryRevision &&
                    ConfigManager.selectConfigName == configName &&
                    RemoteControlManager.selectConfig == nil &&
                    ExitManager.shared.quitState == .idle
            }
            guard permitted, !suspended else {
                throw StartMetaError.pushConfigFailed("Automatic recovery deferred while network or proxy state is changing.")
            }
        }
        switch await ApiRequest.requestConfigUpdate(configPath: composedPath) {
        case .rejected(let error):
            throw StartMetaError.pushConfigFailed(error)
        case .applied(let lanWarning):
            try Task.checkCancellation()
            await delegate?.clashProcessDidUpdateConfig(self)
            try Task.checkCancellation()
            if let lanWarning {
                await ConfigReloadManager.showLANUpdateWarning(lanWarning)
            }
        }
	}

	private func usedPorts() async -> String? {
		do {
			return try await PrivilegedHelperManager.shared.request(ProxyConfigHelperMessages.GetUsedPorts())
		} catch {
			Logger.log("helperNotFound, getUsedPorts failed", level: .error)
			return nil
		}
	}

	private func iCloudURL() async -> URL? {
		await ICloudManager.shared.getUrl()
	}
	
// MARK: launch path
	
	private static func unzipMetaCore() -> String? {
		guard let corePath = Paths.defaultCorePath(),
			  let gzPath = Paths.defaultCoreGzPath() else { return "Paths error" }
		let fm = FileManager.default
		do {
			let data = try Data(contentsOf: .init(fileURLWithPath: gzPath)).gunzipped()

			if !fm.fileExists(atPath: corePath.deletingLastPathComponent().path) {
				try fm.createDirectory(at: corePath.deletingLastPathComponent(), withIntermediateDirectories: true)
			}

			try data.write(to: corePath, options: .atomic)
			return nil
		} catch let error {
			let msg = "Unzip Meta failed: \(error)"
			Logger.log(msg, level: .error)
			return msg
		}
	}

    // Drain while the child is running so a full pipe cannot prevent exit.
    // Keep bounded diagnostics even when a subprocess is unexpectedly verbose.
    private static func drainOutput(_ pipe: Pipe, keepTail: Bool) -> Data {
        let reader = pipe.fileHandleForReading
        let limit = 16 * 1024
        var result = Data()
        while true {
            let chunk = reader.availableData
            guard !chunk.isEmpty else { return result }
            if keepTail {
                if chunk.count >= limit {
                    result = Data(chunk.suffix(limit))
                } else {
                    let overflow = result.count + chunk.count - limit
                    if overflow > 0 { result.removeFirst(overflow) }
                    result.append(chunk)
                }
            } else if result.count < limit {
                result.append(contentsOf: chunk.prefix(limit - result.count))
            }
        }
    }

	static func verifyCoreFile(_ path: String) -> (version: String, date: Date?)? {
		guard ensureCoreExecutable(path) else { return nil }

		let proc = Process()
		proc.executableURL = .init(fileURLWithPath: path)
		proc.arguments = ["-v"]
		let pipe = Pipe()
		proc.standardOutput = pipe
		do {
			try proc.run()
		} catch let error {
			Logger.log(error.localizedDescription)
			return nil
		}
        // A selected executable may ignore -v and start a long-running service.
        let timeout = DispatchWorkItem {
            if proc.isRunning { proc.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: timeout)
        defer { timeout.cancel() }
        let data = drainOutput(pipe, keepTail: false)
        proc.waitUntilExit()

        guard proc.terminationStatus == 0 else { return nil }
        let out = String(decoding: data, as: UTF8.self)

		Logger.log("verify core path: \(path)")
		Logger.log("-v out: \(out)")
		
		let outs = out
			.split(separator: "\n")
			.first {
				$0.starts(with: "Clash Meta") || $0.starts(with: "Mihomo Meta")
			}?.split(separator: " ")
			.map(String.init)

		guard let outs,
			  outs.count == 13,
			  (outs[0] == "Clash" || outs[0] == "Mihomo"),
			  outs[1] == "Meta",
			  outs[3] == "darwin" else {
			return nil
		}

		let version = outs[2]

		let dateString = [outs[7], outs[8], outs[9], outs[10], outs[12]].joined(separator: "-")
		let f = DateFormatter()
		f.dateFormat = "E-MMM-d-HH:mm:ss-yyyy"
		f.timeZone = .init(abbreviation: outs[11])
		let date = f.date(from: dateString)

		return (version: version, date: date)
	}

	private static func validateDefaultCore(_ md5: String) -> Bool {
        guard let path = Paths.defaultCorePath()?.path,
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              attrs[.type] as? FileAttributeType == .typeRegular else { return false }

        #if DEBUG
        if md5.count != 32 { return true }
        #endif
        let proc = Process()
        proc.executableURL = .init(fileURLWithPath: "/sbin/md5")
        proc.arguments = ["-q", path]
        let pipe = Pipe()
        proc.standardOutput = pipe

        do {
            try proc.run()
        } catch {
            Logger.log("Unable to read internal core checksum: \(error.localizedDescription)", level: .error)
            return false
        }

        proc.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard proc.terminationStatus == 0,
              let digest = String(data: data, encoding: .utf8) else { return false }
        return md5 == digest.trimmingCharacters(in: .newlines)
    }

    private static func ensureCoreExecutable(_ path: String) -> Bool {
        guard !FileManager.default.isExecutableFile(atPath: path) else { return true }

        let proc = Process()
        proc.executableURL = .init(fileURLWithPath: "/bin/chmod")
        proc.arguments = ["+x", path]
        do {
            try proc.run()
        } catch {
            Logger.log("chmod +x failed. \(error.localizedDescription)")
            return false
        }
        proc.waitUntilExit()
        return proc.terminationStatus == 0
    }

// MARK: verify config file
	
	static func verify(_ confPath: String, confFilePath: String, md5: String = ClashProcess.metaCoreMd5) -> String? {
		do {
			guard let path = resolveLaunchPath(md5: md5).path else {
				return "Test failed: Meta core is unavailable."
			}
			
			let proc = Process()
			proc.executableURL = .init(fileURLWithPath: path)
			var args = [
				"-t",
				"-d",
				confPath
			]
			if confFilePath != "" {
				args.append(contentsOf: [
					"-f",
					confFilePath
				])
			}
			let pipe = Pipe()
			proc.standardOutput = pipe
			
			proc.arguments = args
			try proc.run()
            // Mihomo emits the config verdict at the end.
            let output = drainOutput(pipe, keepTail: true)
			proc.waitUntilExit()
			
			guard proc.terminationStatus == 0 else {
				return "Test failed, status \(proc.terminationStatus)"
			}
			
			let string = String(decoding: output, as: UTF8.self)
			
			let task = MetaTask()
			
			let results = string.split(separator: "\n").map(String.init).map(task.formatMsg(_:))
			
			guard let re = results.last else {
				return "Test failed, no found output."
			}
			
			if re.hasPrefix("configuration file"),
			   re.hasSuffix("test is successful") {
				return nil
			} else if re.hasPrefix("configuration file"),
					  re.hasSuffix("test failed") {
				return results.count > 1
				? results[results.count - 2]
				: "Test failed, unknown result."
			} else {
				return re
			}
		} catch let error {
			return "\(error)"
		}
	}

// MARK: age decrypt

	static func ageDecrypt(key: String, inputPath: String, outputPath: String) -> String? {
		do {
			let proc = Process()
			proc.executableURL = Paths.defaultCorePath()
			proc.arguments = [
				"age",
                "decrypt",
				key,
				inputPath,
				outputPath
			]

			let pipe = Pipe()
			proc.standardOutput = pipe
			proc.standardError = pipe

            try proc.run()
            let data = drainOutput(pipe, keepTail: true)
            proc.waitUntilExit()

            guard proc.terminationStatus == 0 else {
                let output = String(decoding: data, as: UTF8.self)
				return "Decrypt failed, status \(proc.terminationStatus): \(output)"
			}

			return nil
		} catch {
			return "\(error)"
		}
	}
}
