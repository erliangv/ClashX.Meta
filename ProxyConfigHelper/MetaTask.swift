//
//  MetaTask.swift
//  com.metacubex.ClashX.ProxyConfigHelper


import Cocoa
import Subprocess
import System

private actor StartLogs {
    private var logs = [String]()

    func appendLogs(_ items: [String]) {
        logs.append(contentsOf: items)
    }

    func logsString() -> String {
        logs.joined(separator: "\n")
    }
}

class MetaTask: NSObject {
    private enum StartError: LocalizedError {
        case invalidConfig

        var errorDescription: String? {
            switch self {
            case .invalidConfig:
                return "Can't decode config file."
            }
        }
    }

    struct MetaCurl: Decodable {
        let hello: String
    }

    // MARK: - Properties

    private static let label = "com.metacubex.ClashX.ProxyConfigHelper.meta"
    private static let plistFileName = "com.metacubex.ClashX.ProxyConfigHelper.meta.plist"
    private static let plistDir = "/Library/LaunchDaemons"
    private static var plistPath: String { "\(plistDir)/\(plistFileName)" }

    @MainActor private var generation: UInt64 = 0
    @MainActor private var launchCommands: Task<Void, Error>?
    @MainActor private var stopCommands: Task<Void, Error>?

    private func stdoutLogPath(_ confPath: String, server: MetaServer) -> String {
        "\(confPath)/logs/\(server.sessionId)/\(kCoreLogName)"
    }

    private func stderrLogPath(_ confPath: String, server: MetaServer) -> String {
        "\(confPath)/logs/\(server.sessionId)/\(kCoreCrashLogName)"
    }

    // MARK: - Public API

    @MainActor
    func start(_ path: String,
               confPath: String,
               confFilePath: String,
               confJSON: String) async -> String? {
        guard stopCommands == nil, launchCommands == nil else {
            return "The Mihomo launch service is busy."
        }
        guard let result = try? JSONDecoder().decode(MetaServer.self, from: Data(confJSON.utf8)) else {
            return StartError.invalidConfig.localizedDescription
        }
        generation &+= 1
        let currentGeneration = generation
        let commands = Task {
            if await terminateExistingMeta() {
                try validateLaunch(currentGeneration)
                try await Task.sleep(seconds: 1)
            }
            try validateLaunch(currentGeneration)
            try writePlist(path: path, confPath: confPath, confFilePath: confFilePath, server: result)
            _ = try? await run(.name("launchctl"), arguments: ["unload", Self.plistPath], output: .discarded)
            try validateLaunch(currentGeneration)
            _ = try await run(.name("launchctl"), arguments: ["load", Self.plistPath], output: .discarded)
            try validateLaunch(currentGeneration)
            _ = try await run(.name("launchctl"), arguments: ["start", Self.label], output: .discarded)
        }
        launchCommands = commands
        let outcome = await commands.result
        // A concurrent stop owns clearing the in-flight state in that case.
        guard generation == currentGeneration else { return "Mihomo startup was interrupted." }
        launchCommands = nil
        if case let .failure(error) = outcome {
            return "Start meta error: \(error.localizedDescription)."
        }

        let ready = await probeReadiness(result, logPath: stdoutLogPath(confPath, server: result))
        return generation == currentGeneration ? ready : "Mihomo startup was interrupted."
    }

    @MainActor
    private func validateLaunch(_ ticket: UInt64) throws {
        guard ticket == generation else { throw CancellationError() }
        try Task.checkCancellation()
    }

    @MainActor
    func stop() async throws {
        if let stopCommands {
            try await stopCommands.value
            return
        }
        generation &+= 1
        let pendingLaunch = launchCommands
        let commands = Task {
            // Wait for a running launch command so it cannot undo the shutdown.
            _ = await pendingLaunch?.result
            _ = try? await run(.path("/bin/launchctl"), arguments: ["stop", Self.label], output: .discarded)
            let unload = try? await run(.path("/bin/launchctl"), arguments: ["unload", Self.plistPath],
                                        output: .discarded)
            if unload?.terminationStatus.isSuccess != true {
                // Unload can fail because the job was already absent. Confirm
                // that with the helper's launchd job list before removing its plist.
                let listing = try? await run(.path("/bin/launchctl"), arguments: ["list"],
                                             output: .string(limit: 524288))
                guard let listing, listing.terminationStatus.isSuccess,
                      let output = listing.standardOutput,
                      Self.jobIsAbsent(in: output, label: Self.label) else {
                    throw StopError.unconfirmed
                }
            }
            do {
                try FileManager.default.removeItem(atPath: Self.plistPath)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                // Already removed.
            }
        }
        stopCommands = commands
        defer {
            launchCommands = nil
            stopCommands = nil
        }
        try await commands.value
    }

    private enum StopError: LocalizedError {
        case unconfirmed

        var errorDescription: String? {
            "Could not confirm that launchd unloaded the Mihomo job. Its launch configuration was kept."
        }
    }

    static func jobIsAbsent(in listing: String, label: String) -> Bool {
        let lines = listing.split(whereSeparator: \.isNewline)
        guard let header = lines.first,
              header.split(whereSeparator: \.isWhitespace).map(String.init) == ["PID", "Status", "Label"] else {
            return false
        }
        for line in lines.dropFirst() {
            let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard fields.count == 3 else { return false }
            if fields[2] == label { return false }
        }
        return true
    }

    @discardableResult
    func terminateExistingMeta() async -> Bool {
        let listOutput = (try? await run(
            .name("launchctl"),
            arguments: ["list"],
            output: .string(limit: 65536)
        ).standardOutput) ?? ""

        let isLoaded = listOutput.contains(Self.label)
        if isLoaded {
            _ = try? await run(.name("launchctl"), arguments: ["stop", Self.label], output: .discarded)
            _ = try? await run(.name("launchctl"), arguments: ["unload", Self.plistPath], output: .discarded)
            try? FileManager.default.removeItem(atPath: Self.plistPath)
        }
        _ = try? await run(.name("killall"), arguments: ["com.metacubex.ClashX.ProxyConfigHelper.meta"], output: .discarded)
        return isLoaded
    }

    // MARK: - Utility

    func getUsedPorts() async -> String? {
        guard let output: String = try? await run(
            .path("/usr/sbin/lsof"),
            arguments: ["-nP", "-iTCP", "-sTCP:LISTEN", "-Fn"],
            output: .string(limit: 65536),
            error: .discarded
        ).standardOutput else {
            return ""
        }
        return Self.listeningPorts(from: output)
    }

    static func listeningPorts(from output: String) -> String {
        // lsof's machine-readable name field avoids dependence on column
        // widths, whitespace in process details, or IPv6 address notation.
        let ports = output.split(whereSeparator: \.isNewline).compactMap { line -> Int? in
            guard line.first == "n" else { return nil }
            let address = line.dropFirst()
            guard !address.contains("->"),
                  let delimiter = address.lastIndex(of: ":"),
                  let port = Int(address[address.index(after: delimiter)...]),
                  (1...65535).contains(port) else { return nil }
            return port
        }
        return Set(ports).sorted().map(String.init).joined(separator: ",")
    }

    func testExternalController(_ server: MetaServer) async -> Bool {
        let prefix = "127.0.0.1:"
        guard server.externalController.hasPrefix(prefix),
              let port = Int(server.externalController.dropFirst(prefix.count)),
              (1...65535).contains(port),
              !server.secret.utf8.contains(where: { $0 < 32 || $0 == 127 }) else { return false }

        // Read the authorization header via stdin, not process arguments.
        let header = server.secret.isEmpty ? "" : "Authorization: Bearer \(server.secret)\n"
        let arguments = ["-q", "--fail", "--silent", "--noproxy", "*",
                         "--connect-timeout", "1", "--max-time", "2",
                         "--header", "@-", "http://127.0.0.1:\(port)/"]
        guard let result = try? await run(
            .path("/usr/bin/curl"),
            arguments: Arguments(arguments),
            input: .string(header),
            output: .data(limit: 65536)
        ), result.terminationStatus.isSuccess,
              let reply = try? JSONDecoder().decode(MetaCurl.self, from: result.standardOutput) else { return false }
        return reply.hello == "clash.meta" || reply.hello == "mihomo"
    }

    func formatMsg(_ msg: String) -> String {
        let msgs = msg.split(separator: " ", maxSplits: 2).map(String.init)

        guard msgs.count == 3,
              msgs[1].starts(with: "level"),
              msgs[2].starts(with: "msg") else {
            return msg
        }

        let level = msgs[1].replacingOccurrences(of: "level=", with: "")
        var re = msgs[2].replacingOccurrences(of: "msg=\"", with: "")

        while re.last == "\"" || re.last == "\n" {
            re.removeLast()
        }

        if re.contains("time=") {
            print(re)
        }

        return "[\(level)] \(re)"
    }

    // MARK: - Private

    private func probeReadiness(_ result: MetaServer, logPath: String) async -> String? {
        let logs = StartLogs()
        let tasks: [@Sendable () async -> String?] = [
            { [self] in
                var offset: UInt64 = 0

                while !Task.isCancelled {
                    do { try await Task.sleep(seconds: 0.2) } catch { return nil }
                    guard !Task.isCancelled else { return nil }

                    let (newLines, newOffset) = self.readNewLines(from: logPath, offset: offset)
                    offset = newOffset

                    guard !newLines.isEmpty else { continue }
                    let messages = newLines.map(self.formatMsg)
                    await logs.appendLogs(messages)

                    for message in messages {
                        guard !Task.isCancelled else { return nil }
                        if message.contains("External controller listen error:") || message.contains("External controller serve error:") {
                            return message
                        }

                        if message.contains("RESTful API listening at:"),
                           await self.testExternalController(result) {
                            return await Self.encodeServerResult(result, logs: logs)
                        }
                    }
                }
                return nil
            },
            { [self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(seconds: 0.5) } catch { return nil }
                    guard !Task.isCancelled else { return nil }
                    guard await self.testExternalController(result) else { continue }
                    return await Self.encodeServerResult(result, logs: logs)
                }
                return nil
            },
            {
                do { try await Task.sleep(seconds: 30) } catch { return nil }
                // Only an authenticated readiness probe can return success JSON.
                return "Timed out waiting for the Mihomo controller to become ready."
            }
        ]
        return await Self.firstStartResult(from: tasks)
    }

    private static func encodeServerResult(_ server: MetaServer, logs: StartLogs) async -> String {
        var result = server
        result.log = await logs.logsString()
        return result.jsonString()
    }

    static func firstStartResult(from tasks: [@Sendable () async -> String?]) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            for task in tasks {
                _ = group.addTaskUnlessCancelled { await task() }
            }
            defer { group.cancelAll() }
            for await result in group {
                guard !Task.isCancelled else { return nil }
                if let result { return result }
            }
            return nil
        }
    }

    private func writePlist(path: String, confPath: String, confFilePath: String, server: MetaServer) throws {
        var programArguments = [path, "-d", confPath]
        if !confFilePath.isEmpty {
            programArguments.append(contentsOf: ["-f", confFilePath])
        }

        let plist: [String: Any] = [
            "Label": Self.label,
            "ProgramArguments": programArguments,
            "WorkingDirectory": confPath,
            "EnvironmentVariables": ["SAFE_PATHS": server.safePaths],
            "StandardOutPath": stdoutLogPath(confPath, server: server),
            "StandardErrorPath": stderrLogPath(confPath, server: server),
            "KeepAlive": false
        ]

        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)

        let fm = FileManager.default
        try? fm.removeItem(atPath: Self.plistPath)
        fm.createFile(atPath: Self.plistPath, contents: data)
    }

    private func readNewLines(from path: String, offset: UInt64) -> (lines: [String], newOffset: UInt64) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return ([], offset) }
        defer { handle.closeFile() }

        let fileEnd = handle.seekToEndOfFile()

        if offset > fileEnd {
            handle.seek(toFileOffset: 0)
            let data = handle.availableData
            let content = String(data: data, encoding: .utf8) ?? ""
            let lines = content.components(separatedBy: .newlines).filter { !$0.isEmpty }
            return (lines, UInt64(data.count))
        }

        guard offset < fileEnd else { return ([], offset) }

        handle.seek(toFileOffset: offset)
        let data = handle.availableData
        let newOffset = offset + UInt64(data.count)
        let content = String(data: data, encoding: .utf8) ?? ""
        let lines = content.components(separatedBy: .newlines).filter { !$0.isEmpty }
        return (lines, newOffset)
    }
}
