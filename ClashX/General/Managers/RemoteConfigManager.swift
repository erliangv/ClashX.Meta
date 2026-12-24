//
//  RemoteConfigManager.swift
//  ClashX
//
//  Created by yicheng on 2018/11/6.
//  Copyright © 2018 west2online. All rights reserved.
//

import Cocoa
import Darwin
import Yams

class RemoteConfigManager {
    var configs: [RemoteConfigModel] = []
    var refreshActivity: NSBackgroundActivityScheduler?

    static let shared = RemoteConfigManager()

    private init() {
        if let savedConfigs = UserDefaults.standard.object(forKey: "kRemoteConfigs") as? Data {
            let decoder = JSONDecoder()
            if let loadedConfig = try? decoder.decode([RemoteConfigModel].self, from: savedConfigs) {
                configs = loadedConfig
            } else {
                assertionFailure()
            }
        }
        migrateOldRemoteConfig()
        setupAutoUpdateTimer()
    }

    func saveConfigs() {
        Logger.log("Saving Remote Config Setting")
        let encoder = JSONEncoder()
        if let encoded = try? encoder.encode(configs) {
            UserDefaults.standard.set(encoded, forKey: "kRemoteConfigs")
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .dashboardSubscriptionsChanged, object: nil)
        }
    }

    func migrateOldRemoteConfig() {
        if let url = UserDefaults.standard.string(forKey: "kRemoteConfigUrl"),
           let name = URL(string: url)?.host {
            configs.append(RemoteConfigModel(url: url, name: name))
            UserDefaults.standard.removeObject(forKey: "kRemoteConfigUrl")
            saveConfigs()
        }
    }

    func setupAutoUpdateTimer() {
        refreshActivity?.invalidate()
        refreshActivity = nil
        guard RemoteConfigManager.autoUpdateEnable else {
            Logger.log("autoUpdateEnable did not enable,autoUpateTimer invalidated.")
            return
        }
        Logger.log("set up autoUpateTimer")

        refreshActivity = NSBackgroundActivityScheduler(identifier: "com.ClashX.configupdate")
        refreshActivity?.repeats = true
        refreshActivity?.interval = 60 * 60 * 2 // Two hour
        refreshActivity?.tolerance = 60 * 60

        refreshActivity?.schedule { [weak self] completionHandler in
            Task {
                // Keep the background activity active until its actual work finishes.
                await self?.autoUpdateCheckIfNeeded()
                completionHandler(.finished)
            }
        }
    }

    static var autoUpdateEnable: Bool {
        get {
            return UserDefaults.standard.object(forKey: "kAutoUpdateEnable") as? Bool ?? true
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "kAutoUpdateEnable")
            RemoteConfigManager.shared.setupAutoUpdateTimer()
        }
    }

    @objc func autoUpdateCheck() {
        Task {
            await autoUpdateCheckIfNeeded()
        }
    }

    func autoUpdateCheckIfNeeded() async {
        guard RemoteConfigManager.autoUpdateEnable else { return }
        Logger.log("Tigger config auto update check")
        await updateCheck()
    }

    @MainActor
    func updateCheck(ignoreTimeLimit: Bool = false, showNotification: Bool = false) async {
        await withTaskGroup(of: Void.self) { group in
            configs.forEach { config in
                guard !config.updating else { return }
                let timeLimitNoMantians = Date().timeIntervalSince(config.updateTime ?? Date(timeIntervalSince1970: 0)) < Settings.configAutoUpdateInterval

                guard !timeLimitNoMantians || ignoreTimeLimit else {
                    Logger.log("[Auto Upgrade] Bypassing \(config.name) due to time check")
                    return
                }
                Logger.log("[Auto Upgrade] Requesting \(config.name)")
                config.updating = true
                NotificationCenter.default.post(name: .dashboardSubscriptionsChanged, object: nil)
                group.addTask { [weak self, weak config] in
                    guard let self, let config else { return }
                    let error = await RemoteConfigManager.updateConfig(config: config)
                    await self.handleUpdateCheckResult(for: config, error: error, showNotification: showNotification)
                }
            }
        }

        saveConfigs()
    }

    @MainActor
    private func handleUpdateCheckResult(for config: RemoteConfigModel,
                                         error: String?,
                                         showNotification: Bool) async {
        config.updating = false
        defer { NotificationCenter.default.post(name: .dashboardSubscriptionsChanged, object: nil) }
        if error == nil {
            config.updateTime = Date()
        }

        guard config.name == ConfigManager.selectConfigName else {
            Logger.log("[Auto Upgrade] Finish \(config.name) result: \(error ?? "succeed")")
            return
        }

        if let error {
            if showNotification {
                UserNotificationCenter.shared.post(title: NSLocalizedString("Remote Config Update Fail", comment: ""),
                                                   info: "\(config.name): \(error)")
            }
            Logger.log("[Auto Upgrade] Finish \(config.name) result: \(error)")
            return
        }

        if showNotification {
            let info = "\(config.name): \(NSLocalizedString("Succeed!", comment: ""))"
            UserNotificationCenter.shared.post(title: NSLocalizedString("Remote Config Update", comment: ""), info: info)
        }

        await ConfigReloadManager.shared.updateConfig(
            showNotification: false,
            onlyIfSelected: config.name
        )
        Logger.log("[Auto Upgrade] Finish \(config.name) result: \(error ?? "succeed")")
    }

    private enum SubscriptionDownloadError: Error {
        case invalidURL
        case transport
        case httpStatus(Int)
        case invalidBody

        var message: String {
            let title = NSLocalizedString("Download fail", comment: "")
            if case .httpStatus(let status) = self {
                return "\(title) (HTTP \(status))"
            }
            return title
        }
    }

    static func subscriptionUserAgent(custom: String?, appVersion: String) -> String {
        if let custom = custom?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty, custom.rangeOfCharacter(from: .controlCharacters) == nil {
            return custom
        }

        // Subscription servers can select their response format using this header.
        // Identify the actual client instead of relying on URLSession's platform default.
        let product = "ClashX Meta"
        let version = appVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !version.isEmpty, version.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 46 || $0 == 95
        }) else { return product }
        return "\(product)/\(version)"
    }

    private static func getRemoteConfigData(
        config: RemoteConfigModel,
        session: URLSession = .shared
    ) async -> Result<(content: String, suggestedFilename: String?, usage: RemoteSubscriptionUsage?), SubscriptionDownloadError> {
        guard let url = URL(string: config.url),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else {
            return .failure(.invalidURL)
        }

        do {
            var urlRequest = URLRequest(url: url, cachePolicy: .reloadIgnoringCacheData)
            urlRequest.setValue(
                subscriptionUserAgent(custom: config.userAgent, appVersion: AppVersionUtil.currentVersion),
                forHTTPHeaderField: "User-Agent"
            )
            let (data, response) = try await session.data(for: urlRequest)
            guard let http = response as? HTTPURLResponse else { return .failure(.transport) }
            // An HTTP error page or a partial response must not reach the YAML verifier.
            guard (200..<300).contains(http.statusCode), http.statusCode != 206 else {
                return .failure(.httpStatus(http.statusCode))
            }
            guard let body = String(data: data, encoding: .utf8),
                  body.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted) != nil else {
                return .failure(.invalidBody)
            }
            return .success((body, response.suggestedFilename, RemoteSubscriptionUsage.parse(http.value(forHTTPHeaderField: "Subscription-Userinfo"))))
        } catch {
            return .failure(.transport)
        }
    }

    static func updateConfig(config: RemoteConfigModel) async -> String? {
        let download: (content: String, suggestedFilename: String?, usage: RemoteSubscriptionUsage?)
        switch await getRemoteConfigData(config: config) {
        case .success(let result):
            download = result
        case .failure(let error):
            return error.message
        }

        let (newConfig, error) = decryptConfig(string: download.content, config: config)
        
        guard let newConfig, error == nil else {
            return NSLocalizedString("Decrypt config fail", comment: "") + ", " + "\(error ?? "unknown")"
        }
        
        let verifyRes = verifyConfig(string: newConfig)
        if let error = verifyRes {
            return NSLocalizedString("Remote Config Format Error", comment: "") + ": " + error
        }

        let configName = config.name
        let usesICloud = ICloudManager.shared.useICloudRelay.value
        let directory: URL?
        if usesICloud {
            directory = await ICloudManager.shared.getUrl()
        } else {
            directory = URL(fileURLWithPath: kConfigFolderPath, isDirectory: true)
        }
        guard let directory else { return NSLocalizedString("Download fail", comment: "") }

        let suggestion: String?
        if config.isPlaceHolderName, configName != ConfigManager.selectConfigName,
           let filename = download.suggestedFilename {
            let name = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
            suggestion = !name.isEmpty && name != "." && name != ".." && name != configName
                && !shared.configs.contains(where: { $0.name == name }) ? name : nil
        } else {
            suggestion = nil
        }

        let suspendedCloudWatch = await MainActor.run {
            guard configName == ConfigManager.selectConfigName,
                  usesICloud == ICloudManager.shared.useICloudRelay.value else { return false }
            if usesICloud {
                ConfigFileManager.shared.stopWatchConfigFile()
            } else {
                ConfigFileManager.shared.pauseForNextChange()
            }
            return usesICloud
        }

        let saveError: String?
        do {
            let fallback = directory.appendingPathComponent(Paths.configFileName(for: configName))
            let preferred = suggestion.map { directory.appendingPathComponent(Paths.configFileName(for: $0)) }
            let usedSuggestion = try saveSubscription(newConfig, fallback: fallback, preferred: preferred)
            if usedSuggestion, let suggestion { config.name = suggestion }
            config.isPlaceHolderName = false
            config.subscriptionUsage = download.usage
            saveError = nil
        } catch {
            saveError = error.localizedDescription
        }

        if suspendedCloudWatch {
            // The old watcher held the replaced inode. Reattach on both success
            // and failure, to the current selection rather than the downloaded profile.
            await ConfigManager.watchCurrentConfigFile()
        }
        return saveError
    }

    private static func saveSubscription(_ content: String, fallback: URL, preferred: URL?) throws -> Bool {
        if let preferred {
            // A server-provided file name must never replace a local profile.
            // Publish the file only once fully written, even if another import
            // claims the suggested name after the model's name check.
            let staging = preferred.deletingLastPathComponent().appendingPathComponent(".subscription-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: staging) }
            try content.write(to: staging, atomically: true, encoding: .utf8)
            let installed = try staging.withUnsafeFileSystemRepresentation { source in
                try preferred.withUnsafeFileSystemRepresentation { destination in
                    guard let source, let destination else { throw POSIXError(.EINVAL) }
                    if renamex_np(source, destination, UInt32(RENAME_EXCL)) == 0 { return true }
                    let code = errno
                    if code == EEXIST || code == ENOTSUP || code == EINVAL { return false }
                    throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                }
            }
            if installed { return true }
        }

        try content.write(to: fallback, atomically: true, encoding: .utf8)
        return false
    }

    static func createCacheConfig(string: String) -> String? {
		let path = Paths.cacheConfigs()
        let confPath = path + "/\(UUID().uuidString).yaml"

        let fm = FileManager.default
        try? fm.createDirectory(atPath: path, withIntermediateDirectories: true)

        if fm.fileExists(atPath: confPath) {
            try? fm.removeItem(atPath: confPath)
        }

        guard fm.createFile(atPath: confPath, contents: string.data(using: .utf8),
                            attributes: [.posixPermissions: 0o600]) else {
            return nil
        }
        return confPath
    }

    static func verifyConfig(string: String) -> ErrorString? {
        var effectiveConfig = string
        if var yaml = try? Yams.compose(yaml: string), ConfigOverride.normalizeLegacyWebSocketOptions(&yaml) {
            guard let normalized = try? Yams.serialize(node: yaml) else { return "Normalize legacy WebSocket options failed" }
            effectiveConfig = normalized
        }
        guard let confPath = createCacheConfig(string: effectiveConfig) else {
            return "Create verify config file failed"
        }
        
        defer { try? FileManager.default.removeItem(atPath: confPath) }
        return ClashProcess.verify(kConfigFolderPath, confFilePath: confPath)
    }
    
    static func decryptConfig(string: String, config: RemoteConfigModel) -> (config: String?, error: String?) {
        guard let key = config.ageSecretKey else {
            return (string, nil)
        }
        
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("clashx-decrypt-\(UUID().uuidString)", isDirectory: true)
        do {
            // The decryptor creates the plaintext itself. A private parent
            // directory protects it regardless of the child's default umask.
            try fm.createDirectory(at: directory, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
        } catch {
            return (nil, NSLocalizedString("Create age config file failed", comment: "") + ", \(error.localizedDescription)")
        }
        defer { try? fm.removeItem(at: directory) }

        let encrypted = directory.appendingPathComponent("config.yaml.age")
        let plaintext = directory.appendingPathComponent("config.yaml")
        do {
            try string.write(to: encrypted, atomically: true, encoding: .utf8)
        } catch {
            return (nil, NSLocalizedString("Create age config file failed", comment: "") + ", \(error.localizedDescription)")
        }

        if let error = ClashProcess.ageDecrypt(key: key, inputPath: encrypted.path, outputPath: plaintext.path) {
            return (nil, error)
        }

        guard let decrypted = try? String(contentsOf: plaintext, encoding: .utf8) else {
            return (nil, NSLocalizedString("Load decrypted config failed", comment: ""))
        }
        return (decrypted, nil)
    }

    static func showAdd() {
        let alertView = NSAlert()
        alertView.addButton(withTitle: NSLocalizedString("OK", comment: ""))
        alertView.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        alertView.messageText = NSLocalizedString("Update remote config update interval", comment: "")
        let setupView = RemoteConfigUpdateIntervalSettingView()
        setupView.frame = NSRect(x: 0, y: 0, width: 100, height: 22)
        alertView.accessoryView = setupView
        let response = alertView.runModal()

        guard response == .alertFirstButtonReturn else { return }
        let stringValue = setupView.textfield.stringValue
        guard let intValue = Int(stringValue), intValue > 0 else {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.informativeText = NSLocalizedString("Should be a least 1 hour", comment: "")
            alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
            alert.runModal()
            return
        }
        Settings.configAutoUpdateInterval = TimeInterval(intValue * 60 * 60)
        RemoteConfigManager.shared.autoUpdateCheck()
    }
}
