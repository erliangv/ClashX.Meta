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
    var hasPendingConfigOperation: Bool { queuedConfigUpdate != nil }

    private init() {}

    private var configSyncGeneration: UInt64 = 0

    func syncConfig() async {
        configSyncGeneration &+= 1
        let generation = configSyncGeneration
        let controller = RemoteControlManager.selectConfig?.uuid
        guard let config = await ApiRequest.requestConfig(),
              !Task.isCancelled, generation == configSyncGeneration,
              RemoteControlManager.selectConfig?.uuid == controller else { return }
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
        onlyIfSelected expectedConfig: String? = nil,
        diagnoseTunDNS: Bool = false
    ) async -> ErrorString? {
        await enqueueConfigOperation {
            await self.applyConfigUpdate(
                configName: configName,
                showNotification: showNotification,
                expectedConfig: expectedConfig,
                diagnoseTunDNS: diagnoseTunDNS
            )
        }
    }

    // A profile reload and an explicit LAN change must not overwrite each other.
    private func enqueueConfigOperation(
        _ operation: @escaping @MainActor () async -> ErrorString?
    ) async -> ErrorString? {
        configUpdateSequence &+= 1
        let sequence = configUpdateSequence
        let previous = queuedConfigUpdate
        let task = Task { @MainActor in
            _ = await previous?.value
            return await operation()
        }
        queuedConfigUpdate = task
        let result = await task.value
        if configUpdateSequence == sequence {
            queuedConfigUpdate = nil
        }
        return result
    }

    @discardableResult
    func setAllowLan(_ enabled: Bool) async -> Bool {
        let controller = RemoteControlManager.selectConfig?.uuid
        let notConfirmed = NSLocalizedString("Could not confirm the LAN proxy setting. Check the controller connection and try again.", comment: "")
        let error = await enqueueConfigOperation {
            guard RemoteControlManager.selectConfig?.uuid == controller else { return notConfirmed }
            let accepted = await ApiRequest.updateAllowLan(allow: enabled)
            guard RemoteControlManager.selectConfig?.uuid == controller,
                  let current = await ApiRequest.requestConfig(),
                  RemoteControlManager.selectConfig?.uuid == controller else { return notConfirmed }
            ConfigManager.shared.currentConfig = current
            guard accepted, current.allowLan == enabled else { return notConfirmed }
            if controller == nil {
                ConfigOverride.shared.allowLan = enabled
            }
            if enabled && current.usedHttpPort == 0 {
                UserNotificationCenter.shared.post(
                    title: NSLocalizedString("LAN access is enabled, but no HTTP proxy port is listening.", comment: ""),
                    info: NSLocalizedString("For a phone's HTTP proxy, configure an HTTP or mixed port and check whether it is already in use.", comment: ""),
                    notiOnly: false
                )
            }
            return nil
        }
        if let error {
            UserNotificationCenter.shared.post(
                title: NSLocalizedString("LAN proxy setting was not confirmed", comment: ""),
                info: error,
                notiOnly: false
            )
            return false
        }
        return true
    }

    @discardableResult
    func setTunStack(_ requested: ClashTunStack) async -> ErrorString? {
        let unavailable = NSLocalizedString("The local controller is unavailable. Could not change TUN stack.", comment: "")
        let rejected = NSLocalizedString("Mihomo did not confirm the requested TUN stack. Check the running configuration.", comment: "")
        guard RemoteControlManager.selectConfig == nil, ConfigManager.shared.kernelState.isOperational,
              !ProxyManager.shared.isApplyingUserTunChange else { return unavailable }
        let session = ApiRequestTransport.LocalCoreSession.current
        return await enqueueConfigOperation {
            guard RemoteControlManager.selectConfig == nil,
                  session == ApiRequestTransport.LocalCoreSession.current,
                  !ProxyManager.shared.isApplyingUserTunChange,
                  let previous = await ApiRequest.localListenerConfig(in: session) else { return unavailable }
            guard RemoteControlManager.selectConfig == nil,
                  session == ApiRequestTransport.LocalCoreSession.current,
                  !ProxyManager.shared.isApplyingUserTunChange else { return unavailable }
            let oldStack = ClashTunStack(rawValue: previous.tun.stack.lowercased())
            if oldStack == requested { return nil }

            let originalIntent = ProxyManager.shared.state.intent
            let originalSuspend = ProxyManager.shared.state.suspend
            Logger.log("TUN stack change: \(previous.tun.stack) -> \(requested.title), preserve enable=\(previous.tun.enable)")
            let accepted = await ApiRequest.patchLocalTunStack(requested, enable: previous.tun.enable, in: session)
            let observed = await ApiRequest.localListenerConfig(in: session)
            guard RemoteControlManager.selectConfig == nil,
                  session == ApiRequestTransport.LocalCoreSession.current else { return unavailable }
            Logger.log("TUN stack result: accepted=\(accepted), stack=\(observed?.tun.stack ?? "unknown"), enable=\(String(describing: observed?.tun.enable))")
            let intentUnchanged = !ProxyManager.shared.isApplyingUserTunChange &&
                ProxyManager.shared.state.intent.tunEnabled == originalIntent.tunEnabled &&
                ProxyManager.shared.state.intent.tunOverridden == originalIntent.tunOverridden &&
                ProxyManager.shared.state.suspend == originalSuspend
            // GET is authoritative even if the PATCH response was interrupted
            // while the adapter was recreating routes.
            if intentUnchanged, let observed,
               ClashTunStack(rawValue: observed.tun.stack.lowercased()) == requested,
               observed.tun.enable == previous.tun.enable {
                ConfigOverride.shared.tunStack = requested
                ConfigManager.shared.currentConfig = observed
                await ProxyManager.shared.syncTunState(from: observed)
                return nil
            }

            // A failed/unconfirmed switch must not become the saved override.
            // Restore both prior settings when the user's TUN intent has not
            // changed. Never undo a simultaneous user toggle or SSID change.
            if let oldStack, intentUnchanged {
                _ = await ApiRequest.patchLocalTunStack(oldStack, enable: previous.tun.enable, in: session)
            }
            let actual = await ApiRequest.localListenerConfig(in: session)
            if RemoteControlManager.selectConfig == nil,
               session == ApiRequestTransport.LocalCoreSession.current, let actual {
                ConfigManager.shared.currentConfig = actual
                await ProxyManager.shared.syncTunState(from: actual)
            }
            return rejected
        }
    }

    @discardableResult
    func setProxyListenerPorts(_ requested: ProxyListenerPorts) async -> ErrorString? {
        let localOnly = NSLocalizedString("Proxy ports can only be edited on the local controller.", comment: "")
        guard RemoteControlManager.selectConfig == nil else { return localOnly }
        guard requested.isValid else {
            return NSLocalizedString("Enter distinct ports from 0 to 65535. Zero disables a listener.", comment: "")
        }
        let session = ApiRequestTransport.LocalCoreSession.current
        return await enqueueConfigOperation {
            guard RemoteControlManager.selectConfig == nil else { return localOnly }
            return await self.applyProxyListenerPorts(requested, in: session)
        }
    }

    private func applyProxyListenerPorts(_ requested: ProxyListenerPorts,
                                         in session: ApiRequestTransport.LocalCoreSession) async -> ErrorString? {
        let unavailable = NSLocalizedString("Could not read proxy ports from the local controller.", comment: "")
        let rejected = NSLocalizedString(
            "Mihomo did not confirm the requested ports. The previous ports were restored.",
            comment: ""
        )
        let uncertain = NSLocalizedString(
            "Mihomo did not confirm the requested ports, and the previous ports could not be verified. Check the running configuration.",
            comment: ""
        )
        guard let previousConfig = await ApiRequest.localListenerConfig(in: session) else { return unavailable }
        let previous = ProxyListenerPorts(previousConfig)
        if requested == previous { return nil }

        let hadSystemProxy = NetworkChangeNotifier.isCurrentSystemSetToClash(for: previousConfig)
        if hadSystemProxy && requested.http == 0 && requested.socks5 == 0 && requested.mixed == 0 {
            return NSLocalizedString("Turn off the macOS system proxy before disabling all HTTP and SOCKS listeners.", comment: "")
        }
        if let raw = try? await PrivilegedHelperManager.shared.request(ProxyConfigHelperMessages.GetUsedPorts()) {
            let occupied = Set(raw.split(separator: ",").compactMap { Int($0) })
            if let conflict = requested.enabledPorts.subtracting(previous.enabledPorts).intersection(occupied).min() {
                let format = NSLocalizedString("Proxy port %d is already in use.", comment: "")
                return String(format: format, conflict)
            }
        }
        guard RemoteControlManager.selectConfig == nil,
              session == ApiRequestTransport.LocalCoreSession.current else { return unavailable }

        guard let verified = await transitionListenerPorts(from: previous, to: requested, in: session) else {
            return await restoreListenerPorts(previous, in: session) ? rejected : uncertain
        }

        if RemoteControlManager.selectConfig != nil {
            return await restoreListenerPorts(previous, in: session) ? rejected : uncertain
        }
        if hadSystemProxy, !(await ProxyManager.shared.moveOwnedSystemProxy(from: previousConfig, to: verified)) {
            return await restoreListenerPorts(previous, in: session) ? rejected : uncertain
        }

        Settings.proxyListenerPorts = requested
        if RemoteControlManager.selectConfig == nil {
            ConfigManager.shared.currentConfig = verified
            ProxyManager.shared.syncSystemProxyState()
        }
        return nil
    }

    private func transitionListenerPorts(from old: ProxyListenerPorts, to new: ProxyListenerPorts,
                                         in session: ApiRequestTransport.LocalCoreSession) async -> ClashConfig? {
        let staged = old.releasesNeeded(by: new)
        if !staged.isEmpty {
            guard await ApiRequest.patchLocalListenerPorts(staged, in: session),
                  let released = await ApiRequest.localListenerConfig(in: session),
                  staged.keys.allSatisfy({ ProxyListenerPorts(released).parameters[$0] == 0 }) else { return nil }
        }
        guard await ApiRequest.patchLocalListenerPorts(new.parameters, in: session),
              let verified = await ApiRequest.localListenerConfig(in: session),
              ProxyListenerPorts(verified) == new else { return nil }
        return verified
    }

    private func restoreListenerPorts(_ original: ProxyListenerPorts,
                                      in session: ApiRequestTransport.LocalCoreSession) async -> Bool {
        guard let current = await ApiRequest.localListenerConfig(in: session) else { return false }
        let actual = ProxyListenerPorts(current)
        let restored: ClashConfig?
        if actual == original {
            restored = current
        } else {
            restored = await transitionListenerPorts(from: actual, to: original, in: session)
        }
        var visible = restored
        if visible == nil { visible = await ApiRequest.localListenerConfig(in: session) }
        if RemoteControlManager.selectConfig == nil, let visible {
            ConfigManager.shared.currentConfig = visible
            ProxyManager.shared.syncSystemProxyState()
        }
        return restored != nil
    }

    func saveRules(_ rules: [LocalRule], profile: String, original: [LocalRule], layout: RuleLayout? = nil, previous: RuleLayout? = nil) async -> String? {
        await enqueueConfigOperation {
            guard RemoteControlManager.selectConfig == nil, ConfigManager.shared.kernelState.isOperational,
                  ConfigManager.selectConfigName == profile, LocalRule.saved == original,
                  previous == nil || previous == RuleLayout.load(profile) else {
                return "配置或规则已变化，或本地内核不可用。请重新打开编辑器。"
            }
            return await self.applyConfigUpdate(configName: nil, showNotification: false,
                expectedConfig: profile, diagnoseTunDNS: false, candidate: rules, layout: layout)
        }
    }

    private func applyConfigUpdate(
        configName: String?,
        showNotification: Bool,
        expectedConfig: String?,
        diagnoseTunDNS: Bool,
        candidate: [LocalRule]? = nil, layout: RuleLayout? = nil
    ) async -> ErrorString? {
        guard expectedConfig == nil || ConfigManager.selectConfigName == expectedConfig else { return nil }
        // Only the explicit menu action enables reload diagnostics.
        let isManualLocalReload = diagnoseTunDNS && RemoteControlManager.selectConfig == nil
        if candidate == nil { await AppDelegate.shared.startProxyCore() }
        guard expectedConfig == nil || ConfigManager.selectConfigName == expectedConfig else { return nil }
        guard ConfigManager.shared.kernelState.isOperational else {
            // This branch already declined to reload. Report the blocked
            // result without guessing whether launchd still has a live core.
            if isManualLocalReload, !Task.isCancelled, ExitManager.shared.quitState == .idle,
               RemoteControlManager.selectConfig == nil, ConfigManager.shared.kernelState == .disconnected {
                return reportLocalReloadUnavailable()
            }
            return nil
        }

        let config = configName ?? ConfigManager.selectConfigName

        ClashProxy.cleanCache()

        let composed: ConfigOverride.ComposedConfig
        do {
            composed = try await ConfigOverride.shared.composeConfig(
                configName: config,
                diagnoseTunDNS: diagnoseTunDNS && RemoteControlManager.selectConfig == nil,
                candidate: candidate, layout: layout
            )
        } catch is CancellationError {
            return candidate == nil ? nil : "操作已取消"
        } catch {
            guard expectedConfig == nil || ConfigManager.selectConfigName == expectedConfig else { return nil }
            let message = error.localizedDescription
            UpdateConfigAction.showError(text: message, configName: config)
            return message
        }

        // A background update must not reload a different profile chosen during I/O.
        if candidate != nil, ConfigManager.selectConfigName != expectedConfig { return "当前配置已切换" }
        guard expectedConfig == nil || ConfigManager.selectConfigName == expectedConfig else { return nil }
        let outcome = await ApiRequest.requestConfigUpdate(configPath: composed.path)
        guard case .applied(let lanWarning) = outcome else {
            let error = outcome.diagnostic ?? "Config reload failed"
            UpdateConfigAction.showError(text: error, configName: config)
            return error
        }

        if let candidate { LocalRule.saved = candidate }
        layout?.save(config)
        if let newConfigName = configName {
            ConfigManager.selectConfigName = newConfigName
        }

        await handleClashConfigUpdated()

        let tunDNSWarning: String? = if composed.hasTunDNSConflict, RemoteControlManager.selectConfig == nil {
            NSLocalizedString(
                "The profile intercepts port 53 DNS requests in TUN, but Mihomo DNS is disabled. Intercepted requests can fail.",
                comment: ""
            )
        } else {
            nil
        }
        if let tunDNSWarning {
            Logger.log(tunDNSWarning, level: .warning)
        }
        if let lanWarning {
            Self.showLANUpdateWarning(lanWarning)
        } else if let tunDNSWarning {
            UserNotificationCenter.shared.post(
                title: NSLocalizedString("Check TUN DNS settings", comment: ""),
                info: tunDNSWarning
            )
        } else if showNotification {
            UserNotificationCenter.shared.post(
                title: NSLocalizedString("Reload Config Succeed", comment: ""),
                info: NSLocalizedString("Success", comment: "")
            )
        }

        return nil
    }

    private func reportLocalReloadUnavailable() -> ErrorString {
        let message = NSLocalizedString(
            "The local controller is marked disconnected. The configuration was not reloaded. Check the log and try again.",
            comment: ""
        )
        Logger.log(message, level: .warning)
        UserNotificationCenter.shared.post(
            title: NSLocalizedString("Reload Config Fail", comment: ""),
            info: message,
            notiOnly: false
        )
        return message
    }

    static func showLANUpdateWarning(_ warning: String) {
        UserNotificationCenter.shared.post(
            title: NSLocalizedString("Configuration reloaded, but LAN settings could not be applied.", comment: ""),
            info: warning,
            notiOnly: false
        )
    }

    func handleClashConfigUpdated(isInitialApply: Bool = false, isNetworkRecovery: Bool = false) async {
        if isInitialApply {
            ConfigManager.shared.kernelState = .reloadingConfig
        }

        let currentConfig = await ApiRequest.requestConfig()
        if let currentConfig {
            ConfigManager.shared.currentConfig = currentConfig
            if RemoteControlManager.selectConfig == nil, !isInitialApply {
                await AppDelegate.shared.clashProcess.markProfileApplied()
            }
        }

        // A wake recovery uses fresh state, preserves external proxy ownership,
        // and does not need to register SSID observers a second time.
        if !isNetworkRecovery {
            await ProxyManager.shared.reconcileState()

            if isInitialApply {
                await SSIDSuspendTool.shared.setup()
            } else {
                await SSIDSuspendTool.shared.update()
            }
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
        await ConnectionManager.closeConnectionsAfterConfigChange()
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
