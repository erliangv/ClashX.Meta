//
//  ConfigReloadManager.swift
//  ClashX
//

import Cocoa
import RxCocoa
import RxSwift

@MainActor
final class ConfigReloadManager {
    static let shared = ConfigReloadManager()

    private var remoteControlResetTask: Task<Void, Never>?
    private var queuedConfigUpdate: Task<ErrorString?, Never>?
    private var configUpdateSequence: UInt64 = 0

    private init() {}

    func syncConfig() async {
        guard let config = await ApiRequest.requestConfig() else { return }
        ConfigManager.shared.currentConfig = config
    }

    func resetStreamApi() {
        ApiRequestStream.shared.addObserver(AppDelegate.shared)
        ApiRequestStream.shared.resetStreamApis()
    }

    func resetStreamApiIfRemoteControlEnabled() {
        guard RemoteControlManager.selectConfig != nil else { return }
        resetStreamApi()
    }



    func updateLoggingLevel(menuItems: [NSMenuItem]) async {
        _ = await ApiRequest.updateLogLevel(level: ConfigOverride.shared.logLevel)
        menuItems.forEach {
            $0.state = $0.title.lowercased() == ConfigOverride.shared.logLevel.rawValue ? .on : .off
        }
        NotificationCenter.default.post(name: .reloadDashboard, object: nil)
    }

    func setupRemoteControlStreamResetOnIPAddressChange(disposeBag _: DisposeBag) {
        guard remoteControlResetTask == nil else { return }

        remoteControlResetTask = Task { @MainActor in
            for await _ in NetworkChangeNotifier.ipAddressStream(allowIPV6: false) {
                guard !Task.isCancelled else { return }
                ConfigReloadManager.shared.resetStreamApiIfRemoteControlEnabled()
            }
        }
    }

    @discardableResult
    func updateConfig(
        configName: String? = nil,
        showNotification: Bool = true,
        onlyIfSelected expectedConfig: String? = nil
    ) async -> ErrorString? {
        // Keep composing and applying a profile in the same ordered operation.
        // Older I/O must not overtake a newer selection at the kernel or on disk.
        configUpdateSequence &+= 1
        let sequence = configUpdateSequence
        let previous = queuedConfigUpdate
        let task = Task { @MainActor in
            _ = await previous?.value
            return await applyConfigUpdate(
                configName: configName,
                showNotification: showNotification,
                expectedConfig: expectedConfig
            )
        }
        queuedConfigUpdate = task
        let result = await task.value
        if configUpdateSequence == sequence {
            queuedConfigUpdate = nil
        }
        return result
    }

    private func applyConfigUpdate(
        configName: String?,
        showNotification: Bool,
        expectedConfig: String?
    ) async -> ErrorString? {
        guard expectedConfig == nil || ConfigManager.selectConfigName == expectedConfig else { return nil }
        await AppDelegate.shared.startProxyCore()
        guard ConfigManager.shared.kernelState.isOperational,
              expectedConfig == nil || ConfigManager.selectConfigName == expectedConfig else { return nil }

        let config = configName ?? ConfigManager.selectConfigName

        ClashProxy.cleanCache()

        guard let composedPath = await ConfigOverride.shared.composeConfig(configName: config) else {
            return "compose config failed"
        }

        // A background update must not reload a different profile chosen during I/O.
        guard expectedConfig == nil || ConfigManager.selectConfigName == expectedConfig else { return nil }
        let outcome = await ApiRequest.requestConfigUpdate(configPath: composedPath)
        guard case .applied(let lanWarning) = outcome else {
            let error = outcome.diagnostic ?? "Config reload failed"
            UpdateConfigAction.showError(text: error, configName: config)
            return error
        }

        if let newConfigName = configName {
            ConfigManager.selectConfigName = newConfigName
        }

        await handleClashConfigUpdated()

        if let lanWarning {
            Self.showLANUpdateWarning(lanWarning)
        } else if showNotification {
            UserNotificationCenter.shared.post(
                title: NSLocalizedString("Reload Config Succeed", comment: ""),
                info: NSLocalizedString("Success", comment: "")
            )
        }

        return nil
    }

    static func showLANUpdateWarning(_ warning: String) {
        UserNotificationCenter.shared.post(
            title: NSLocalizedString("Configuration reloaded, but LAN settings could not be applied.", comment: ""),
            info: warning,
            notiOnly: false
        )
    }

    func handleClashConfigUpdated(isInitialApply: Bool = false) async {
        if isInitialApply {
            ConfigManager.shared.kernelState = .reloadingConfig
        }

        let currentConfig = await ApiRequest.requestConfig()
        if let currentConfig {
            ConfigManager.shared.currentConfig = currentConfig
        }

        await ProxyManager.shared.reconcileState()

        if isInitialApply {
            await SSIDSuspendTool.shared.setup()
        } else {
            await SSIDSuspendTool.shared.update()
        }

        resetStreamApi()
        await selectProxyGroupWithMemory()
        await MenuItemFactory.recreateProxyMenuItems()
        NotificationCenter.default.post(name: .reloadDashboard, object: nil)

        if isInitialApply {
            ConfigManager.shared.kernelState = .running
        }
    }

    func selectOutBoundModeWithMenory() async {
        _ = await ApiRequest.updateOutBoundMode(mode: ConfigOverride.shared.mode ?? .rule)
        await ConnectionManager.closeAllConnection()
        await syncConfig()
    }

    func removeUnExistProxyGroups() async {
        let action: (([String]) -> Void) = { list in
            let unexists = ConfigManager.selectedProxyRecords.filter {
                !list.contains($0.config)
            }
            ConfigManager.selectedProxyRecords.removeAll {
                unexists.contains($0)
            }
        }

        let list = if ICloudManager.shared.useICloudRelay.value {
            await ICloudManager.shared.getConfigFilesList()
        } else {
            ConfigManager.getConfigFilesList()
        }

        action(list)
    }

    private func selectProxyGroupWithMemory() async {
        let items = [SavedProxyModel](ConfigManager.selectedProxyRecords).filter {
            $0.config == ConfigManager.selectConfigName
        }
        let failedKeys = await withTaskGroup(of: String?.self, returning: [String].self) { group in
            items.forEach { item in
                Logger.log("Auto selecting \(item.group) \(item.selected)", level: .debug)
                let groupName = item.group
                let selected = item.selected
                let itemKey = item.key

                group.addTask {
                    let success = await ApiRequest.updateProxyGroup(group: groupName, selectProxy: selected)
                    return success ? nil : itemKey
                }
            }

            var failedKeys: [String] = []
            for await failedKey in group {
                guard let failedKey else { continue }
                failedKeys.append(failedKey)
            }
            return failedKeys
        }

        guard !failedKeys.isEmpty else { return }
        ConfigManager.selectedProxyRecords.removeAll { model in
            failedKeys.contains(model.key)
        }
    }
}
