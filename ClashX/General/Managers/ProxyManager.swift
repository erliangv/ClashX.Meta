//
//  ProxyManager.swift
//  ClashX
//
//

import Combine
import Foundation
import RxCocoa
import RxSwift

/// Owns user intent, runtime state, and SSID suspend for both the macOS system proxy
/// and the Clash TUN mode. All write paths run through here.
@MainActor
final class ProxyManager: NSObject {
    static let shared = ProxyManager()

    // MARK: - Nested Types

    struct StateSnapshot: Equatable {
        let intent: UserIntent
        let runtime: RuntimeState
        let suspend: SuspendState
    }

    struct UserIntent: Equatable {
        var systemProxyEnabled: Bool
        var tunEnabled: Bool
        var tunOverridden: Bool
    }

    struct RuntimeState: Equatable {
        var systemProxyActive: Bool
        var tunActive: Bool
        /// True when the system proxy was changed by another app while we were running.
        var systemProxySetByOther: Bool
    }

    struct SuspendState: Equatable {
        var isSuspended: Bool
    }

    // MARK: - State

    private(set) var userIntent: UserIntent

    private(set) var runtimeState: RuntimeState {
        didSet { notifyStateChanged() }
    }

    private(set) var suspendState: SuspendState {
        didSet { notifyStateChanged() }
    }

    let stateDidChange = PublishRelay<StateSnapshot>()

    /// Combine mirror of runtimeState.tunActive for SwiftUI (ConfigView toggle sync).
    @Published private(set) var runtimeTunActive: Bool = false

    /// Serialize controller and Helper writes, not just application of their replies.
    private var tunApplyGeneration: UInt64 = 0
    private var pendingTunApply: Task<Bool, Never>?
    private var tunUserGeneration: UInt64 = 0
    @Published private(set) var isApplyingUserTunChange = false
    private var systemProxyUserGeneration: UInt64 = 0
    private var isApplyingUserSystemProxyChange = false
    private var pendingNetworkProxyWrite: Task<Void, Never>?
    private var lastNetworkTunRepair: TimeInterval?
    private(set) var userActionRevision: UInt64 = 0

    var isUserProxyChangeInFlight: Bool {
        isApplyingUserTunChange || isApplyingUserSystemProxyChange
    }

    var state: StateSnapshot {
        .init(intent: userIntent, runtime: runtimeState, suspend: suspendState)
    }

    var isIconActive: Bool {
        if suspendState.isSuspended { return false }
        return runtimeState.systemProxyActive || runtimeState.tunActive
    }

    // MARK: - Initialization

    private override init() {
        self.userIntent = Self.readUserIntent()
        self.runtimeState = RuntimeState(systemProxyActive: false,
                                         tunActive: false,
                                         systemProxySetByOther: false)
        self.suspendState = SuspendState(isSuspended: false)
        // Legacy key from the pre-refactor code path.
        UserDefaults.standard.removeObject(forKey: "restoreSystemProxy")
    }

    // MARK: - User Intent (Persistence)

    private enum Keys {
        static let systemProxyEnabled = "proxyPortAutoSet"
        static let tunEnabled = "restoreTunProxy"
        static let tunOverridden = "tunOverridden"
    }

    private static func readUserIntent(defaults: UserDefaults = .standard) -> UserIntent {
        let tunEnabled = defaults.bool(forKey: Keys.tunEnabled)
        // Before the override flag existed, a saved true value was the user's
        // opt-in to restoring TUN (including the helper's DNS setup).
        // Keep explicit newer choices, and don't turn a legacy false into an override.
        if defaults.object(forKey: Keys.tunOverridden) == nil, tunEnabled {
            defaults.set(true, forKey: Keys.tunOverridden)
        }
        return UserIntent(
            systemProxyEnabled: defaults.bool(forKey: Keys.systemProxyEnabled),
            tunEnabled: tunEnabled,
            tunOverridden: defaults.bool(forKey: Keys.tunOverridden)
        )
    }

    /// Explicit setter: updates in-memory value, persists, and notifies.
    func setIntent(_ newIntent: UserIntent) {
        userIntent = newIntent
        UserDefaults.standard.set(userIntent.systemProxyEnabled, forKey: Keys.systemProxyEnabled)
        UserDefaults.standard.set(userIntent.tunEnabled, forKey: Keys.tunEnabled)
        UserDefaults.standard.set(userIntent.tunOverridden, forKey: Keys.tunOverridden)
        notifyStateChanged()
    }

    // MARK: - Saved Proxy (Restore on Exit)

    /// Snapshot of user's pre-ClashX system proxy, restored on exit
    /// when !Settings.disableRestoreProxy. nil means never saved.
    private var savedProxyInfo: [String: Any]? {
        get { UserDefaults.standard.dictionary(forKey: "kSavedProxyInfo") }
        set { UserDefaults.standard.set(newValue, forKey: "kSavedProxyInfo") }
    }

    // MARK: - State Sync

    func syncTunState(from config: ClashConfig? = nil) async {
        let activeConfig = config ?? ConfigManager.shared.currentConfig
        let isActive = activeConfig?.tun.enable ?? false
        runtimeState.tunActive = isActive
    }

    func syncSystemProxyState() {
        let isClashSet = NetworkChangeNotifier.isCurrentSystemSetToClash()
        let (http, https, socks) = NetworkChangeNotifier.currentSystemProxySetting()
        let hasSetting = http > 0 || https > 0 || socks > 0

        runtimeState.systemProxyActive = isClashSet && hasSetting
        runtimeState.systemProxySetByOther = hasSetting && !isClashSet
    }

    // MARK: - User Actions

    func setSystemProxyEnabled(_ enabled: Bool) async {
        guard RemoteControlManager.selectConfig == nil, ExitManager.shared.quitState == .idle else { return }
        userActionRevision &+= 1
        systemProxyUserGeneration &+= 1
        let request = systemProxyUserGeneration
        isApplyingUserSystemProxyChange = true
        defer {
            if request == systemProxyUserGeneration { isApplyingUserSystemProxyChange = false }
        }
        // An already-issued automatic helper write must finish before the
        // user's new explicit action. A stale recovery cannot win afterward.
        await pendingNetworkProxyWrite?.value
        guard request == systemProxyUserGeneration,
              RemoteControlManager.selectConfig == nil, ExitManager.shared.quitState == .idle else { return }
        syncSystemProxyState()
        // Takeover branch: system proxy was set by another app.
        if runtimeState.systemProxySetByOther {
            if !enabled {
                // User asks to disable: just clear the flag, do NOT touch the
                // system proxy (it currently belongs to the other app).
                runtimeState.systemProxySetByOther = false
                var newIntent = userIntent
                newIntent.systemProxyEnabled = false
                setIntent(newIntent)
                return
            }
            // enabled == true: user wants ClashX to reclaim.
            // Run SSID guard BEFORE any state mutation so Cancel is a no-op.
            let allowed = await SSIDSuspendTool.shared.checkAndHandleOverride(
                isTun: false, requestedEnable: true)
            if !allowed {
                // No state changes (intent, setByOther all untouched).
                notifyStateChanged()
                return
            }
            let success = await enableSystemProxy(skipSavingOriginal: true, reportFailure: true)
            guard success else {
                notifyStateChanged()
                return
            }
            runtimeState.systemProxySetByOther = false
            var newIntent = userIntent
            newIntent.systemProxyEnabled = true
            setIntent(newIntent)
            return
        }

        // Normal branch
        if enabled {
            let allowed = await SSIDSuspendTool.shared.checkAndHandleOverride(
                isTun: false, requestedEnable: true)
            if !allowed {
                notifyStateChanged()
                return
            }
            let success = await enableSystemProxy(reportFailure: true)
            guard success else {
                notifyStateChanged()
                return
            }
            var newIntent = userIntent
            newIntent.systemProxyEnabled = true
            setIntent(newIntent)
        } else {
            guard await disableSystemProxy(force: true) else {
                notifyStateChanged()
                return
            }
            var newIntent = userIntent
            newIntent.systemProxyEnabled = false
            setIntent(newIntent)
        }
    }

    func setTunEnabled(_ enabled: Bool) async {
        guard ExitManager.shared.quitState == .idle else { return }
        userActionRevision &+= 1
        tunUserGeneration &+= 1
        let request = tunUserGeneration
        let controllerID = RemoteControlManager.selectConfig?.uuid
        isApplyingUserTunChange = true
        defer {
            if request == tunUserGeneration {
                isApplyingUserTunChange = false
                notifyStateChanged()
            }
        }
        // Remote TUN is an explicit controller operation, not a preference
        // for this Mac, and must not depend on this Mac's SSID.
        if controllerID != nil {
            _ = await applyTunOnKernel(enabled: enabled, reportFailure: true)
            return
        }
        if enabled {
            let allowed = await SSIDSuspendTool.shared.checkAndHandleOverride(
                isTun: true, requestedEnable: enabled)
            guard allowed, request == tunUserGeneration,
                  controllerID == RemoteControlManager.selectConfig?.uuid else { return }
            let success = await enableTun(reportFailure: true, userRequest: request)
            guard success else { return }
        } else {
            // Keep an explicit Off as the intent even if the controller was
            // unreachable; a later reconciliation should not turn TUN back on.
            _ = await disableTun(reportFailure: true)
        }
        guard request == tunUserGeneration, ExitManager.shared.quitState == .idle,
              controllerID == RemoteControlManager.selectConfig?.uuid else { return }
        var newIntent = userIntent
        newIntent.tunEnabled = enabled
        newIntent.tunOverridden = true
        setIntent(newIntent)
    }

    // MARK: - Unified Recovery Entry

    /// Reconcile all proxy states after config load, network change, or wakeup.
    func reconcileState(preserveExternalProxy: Bool = false) async {
        await syncTunState()
        syncSystemProxyState()
        guard RemoteControlManager.selectConfig == nil else { return }

        if suspendState.isSuspended {
            // SSID suspension applies to ClashX, not another app's proxy.
            if runtimeState.systemProxyActive {
                if preserveExternalProxy, let config = ConfigManager.shared.currentConfig {
                    await clearOwnedSystemProxyForRecovery(config)
                } else {
                    _ = await disableSystemProxy(force: true)
                }
            }
            _ = await disableTun()
            return
        }

        if preserveExternalProxy, let config = ConfigManager.shared.currentConfig {
            // SSID changes are also automatic network changes, not consent to
            // reclaim an unrelated app's proxies. Use the same conservative
            // all-service guard, while keeping explicit actions unchanged.
            if userIntent.systemProxyEnabled && !runtimeState.systemProxyActive {
                _ = await enableSystemProxy(skipSavingOriginal: true, recoveryAllowed: {
                    !self.suspendState.isSuspended && self.userIntent.systemProxyEnabled &&
                        !self.isUserProxyChangeInFlight &&
                        NetworkChangeNotifier.canRestoreLocalProxy(for: config, previous: config)
                })
            } else if !userIntent.systemProxyEnabled && runtimeState.systemProxyActive {
                await clearOwnedSystemProxyForRecovery(config)
            }
        } else {
            await reconcileSystemProxy()
        }
        await reconcileTun()
    }

    func wantsNetworkRecovery(previousTunActive: Bool) -> Bool {
        userIntent.systemProxyEnabled || (userIntent.tunOverridden ? userIntent.tunEnabled : previousTunActive)
    }

    /// Reconcile a freshly observed local controller after the network settles.
    /// Unlike profile/startup reconciliation, this never writes healthy settings
    /// or takes over an unrelated system proxy.
    func recoverAfterNetworkChange(
        observed: ClashConfig, previous: ClashConfig, profile: String,
        session: ApiRequestTransport.LocalCoreSession, revision: UInt64
    ) async {
        func current() -> Bool {
            !Task.isCancelled && ExitManager.shared.quitState == .idle &&
                RemoteControlManager.selectConfig == nil &&
                ConfigManager.shared.currentConfigControllerID == nil &&
                ConfigManager.shared.kernelState == .running &&
                ConfigManager.selectConfigName == profile &&
                ApiRequestTransport.LocalCoreSession.current == session &&
                !ConfigReloadManager.shared.hasPendingConfigOperation &&
                !isUserProxyChangeInFlight && userActionRevision == revision
        }
        guard current(), Settings.disableSSIDList.isEmpty || SSIDSuspendTool.shared.isLocationPermissionResolved else { return }
        let suspended = await SSIDSuspendTool.shared.shouldSuspend()
        guard current() else { return }
        suspendState.isSuspended = suspended
        runtimeState.tunActive = observed.tun.enable
        syncSystemProxyState()

        let wantSystemProxy = userIntent.systemProxyEnabled && !suspended
        let wantTun = (userIntent.tunOverridden ? userIntent.tunEnabled : previous.tun.enable) && !suspended

        func canWrite() -> Bool {
            current() && suspendState.isSuspended == suspended
        }

        // The existing helper writes all eligible network services. Check all
        // of them (including PAC/WPAD) immediately before calling it; if any
        // foreign state is present, do not issue the write.
        if wantSystemProxy && !runtimeState.systemProxyActive && pendingNetworkProxyWrite == nil {
            let task = Task { @MainActor in
                guard canWrite(),
                      NetworkChangeNotifier.canRestoreLocalProxy(for: observed, previous: previous) else {
                    Logger.log("Network recovery: preserving external or unreadable system proxy settings", level: .info)
                    return
                }
                let restored = await self.enableSystemProxy(skipSavingOriginal: true, recoveryAllowed: {
                    canWrite() && NetworkChangeNotifier.canRestoreLocalProxy(for: observed, previous: previous)
                })
                self.syncSystemProxyState()
                if restored { Logger.log("Network recovery: reapplied system proxy", level: .info) }
            }
            pendingNetworkProxyWrite = task
            await task.value
            pendingNetworkProxyWrite = nil
        } else if !wantSystemProxy && pendingNetworkProxyWrite == nil {
            // Disable only settings still exactly owned by ClashX, under the
            // helper's preferences lock. Never use unconditional DisableProxy.
            let owned = [observed, previous].first {
                NetworkChangeNotifier.isCurrentSystemSetToClash(for: $0)
            }
            if let owned {
                let task = Task { @MainActor in
                    guard canWrite(),
                          NetworkChangeNotifier.isCurrentSystemSetToClash(for: owned) else { return }
                    await self.clearOwnedSystemProxyForRecovery(owned)
                }
                pendingNetworkProxyWrite = task
                await task.value
                pendingNetworkProxyWrite = nil
            }
        }
        guard canWrite(), self.pendingTunApply == nil,
              NetworkChangeNotifier.getPrimaryInterface() != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if wantTun, let lastNetworkTunRepair, now - lastNetworkTunRepair < 15 { return }

        let missingTun = observed.tun.enable && NetworkChangeNotifier.knownTunInterfaceIsMissing(observed.tun.device)
        if wantTun && (!observed.tun.enable || missingTun) {
            // Do not toggle a healthy TUN. If an explicitly named device has
            // vanished, retry enable once and verify the device before DNS.
            lastNetworkTunRepair = now
            _ = await enableTun(isRecovery: true)
        } else if !wantTun && observed.tun.enable {
            // Explicit Off and SSID suspension must never be delayed by a
            // previous enable/DNS repair attempt.
            _ = await disableTun(isRecovery: true)
        } else if let dns = NetworkChangeNotifier.configuredPrimaryServiceDNS(),
                  (wantTun && !ConfigManager.keepSystemDNSWithTun && dns != [ConfigManager.metaTunDNS]) ||
                    (!wantTun && dns == [ConfigManager.metaTunDNS]) {
            // A healthy TUN can lose its DNS override when the primary service
            // changes. The helper already guards DNS ownership; repair DNS
            // separately without issuing a TUN PATCH.
            lastNetworkTunRepair = now
            _ = await applyTunOnKernel(enabled: wantTun, reportFailure: false, isRecovery: true, dnsOnly: true)
        }
    }

    private func clearOwnedSystemProxyForRecovery(_ config: ClashConfig) async {
        do {
            let message = ProxyConfigHelperMessages.RestoreOwnedProxyOnExit(
                currentPort: config.usedHttpPort, socksPort: config.usedSocksPort,
                info: try ProxyConfigHelperPropertyList([:]),
                filterInterface: Settings.filterInterface, ignoreList: Settings.proxyIgnoreList)
            if let error = try await PrivilegedHelperManager.shared.request(message) {
                Logger.log("Network recovery: could not clear owned proxy: \(error)", level: .warning)
            }
        } catch {
            Logger.log("Network recovery: could not clear owned proxy", level: .warning)
        }
        syncSystemProxyState()
    }

    // MARK: - SSID Suspend

    func setSuspended(_ suspended: Bool) async {
        guard suspended != suspendState.isSuspended else { return }
        suspendState.isSuspended = suspended
        // Let an already-issued recovery finish first, then enforce the
        // latest SSID state. The old recovery checks the new suspend flag.
        await pendingNetworkProxyWrite?.value
        guard suspendState.isSuspended == suspended else { return }
        await reconcileState(preserveExternalProxy: true)
    }

    // MARK: - System Proxy Helpers

    private func reconcileSystemProxy() async {
        guard !suspendState.isSuspended else { return }

        if userIntent.systemProxyEnabled {
            _ = await enableSystemProxy()
        } else if runtimeState.systemProxyActive {
            _ = await disableSystemProxy(force: true)
        }
    }

    @discardableResult
    private func enableSystemProxy(skipSavingOriginal: Bool = false, reportFailure: Bool = false,
                                   recoveryAllowed: (() -> Bool)? = nil) async -> Bool {
        guard RemoteControlManager.selectConfig == nil,
              ConfigManager.shared.currentConfigControllerID == nil,
              let config = ConfigManager.shared.currentConfig else { return false }
        if config.listenerExcludesLocalIPv4 {
            Logger.log("System proxy not applied: the local proxy listener does not include 127.0.0.1", level: .warning)
            if reportFailure {
                UserNotificationCenter.shared.post(
                    title: NSLocalizedString("The system proxy could not be enabled.", comment: ""),
                    info: NSLocalizedString("This profile listens on another IPv4 address. To use the macOS system proxy, bind the local proxy to 127.0.0.1.", comment: ""),
                    notiOnly: false
                )
            }
            return false
        }
        let port = config.usedHttpPort
        let socketPort = config.usedSocksPort
        guard (0...65535).contains(port), (0...65535).contains(socketPort),
              port > 0 || socketPort > 0 else {
            Logger.log("enableSystemProxy fail: invalid port \(port) \(socketPort)", level: .error)
            return false
        }

        // Snapshot user's pre-ClashX proxy once, so disable can restore it.
        // Takeover branch skips save (system is someone else's proxy).
        if !skipSavingOriginal, !Settings.disableRestoreProxy, savedProxyInfo == nil {
            guard await saveCurrentProxySetting() else {
                if reportFailure, !Task.isCancelled {
                    UserNotificationCenter.shared.post(
                        title: NSLocalizedString("The system proxy could not be enabled.", comment: ""),
                        info: NSLocalizedString("ClashX Meta could not save the current proxy settings. macOS proxy settings were not changed.", comment: ""),
                        notiOnly: false
                    )
                }
                return false
            }
        }
        guard !Task.isCancelled, RemoteControlManager.selectConfig == nil,
              ConfigManager.shared.currentConfigControllerID == nil,
              let current = ConfigManager.shared.currentConfig,
              current.usedHttpPort == port, current.usedSocksPort == socketPort,
              !current.listenerExcludesLocalIPv4,
              recoveryAllowed?() ?? true else { return false }

        do {
            let message = ProxyConfigHelperMessages.EnableProxy(
                port: port,
                socksPort: socketPort,
                pac: nil,
                filterInterface: Settings.filterInterface,
                ignoreList: Settings.proxyIgnoreList
            )
            if let error = try await PrivilegedHelperManager.shared.request(message) {
                Logger.log("enableSystemProxy \(error)", level: .error)
                return false
            } else {
                runtimeState.systemProxyActive = true
                return true
            }
        } catch {
            Logger.log("enableSystemProxy failed: \(error)", level: .error)
            return false
        }
    }

    private func saveCurrentProxySetting() async -> Bool {
        do {
            let payload = try await PrivilegedHelperManager.shared.request(
                ProxyConfigHelperMessages.GetCurrentProxySetting())
            guard !Task.isCancelled else { return false }
            savedProxyInfo = try payload.dictionary()
            Logger.log("saveCurrentProxySetting done", level: .debug)
            return true
        } catch {
            Logger.log("saveCurrentProxySetting failed: \(error)", level: .error)
            return false
        }
    }

    @discardableResult
    private func disableSystemProxy(force: Bool = false) async -> Bool {
        guard RemoteControlManager.selectConfig == nil else { return false }
        // 1) force or user opted out of restore or savedProxyInfo nil/empty -> DisableProxy (clear all)
        // 2) otherwise -> RestoreProxy (re-apply savedProxyInfo)
        // Per decision: empty savedProxyInfo (user had no proxy originally) is
        // NOT treated as restorable. Use force-disable (clear all) instead.
        let shouldRestore = !force
            && !Settings.disableRestoreProxy
            && savedProxyInfo != nil
            && !(savedProxyInfo!.isEmpty)

        if shouldRestore, let info = savedProxyInfo {
            do {
                let infoPlist = try ProxyConfigHelperPropertyList(info)
                let port = ConfigManager.shared.currentConfig?.usedHttpPort ?? 0
                let socketPort = ConfigManager.shared.currentConfig?.usedSocksPort ?? 0
                let message = ProxyConfigHelperMessages.RestoreProxy(
                    currentPort: port,
                    socksPort: socketPort,
                    info: infoPlist,
                    filterInterface: Settings.filterInterface)
                if let error = try await PrivilegedHelperManager.shared.request(message) {
                    Logger.log("restoreSystemProxy \(error), fallback to disable", level: .error)
                    guard await sendDisableProxy() else { return false }
                    // XPC fail: keep savedProxyInfo for next attempt
                } else {
                    Logger.log("restoreSystemProxy done", level: .debug)
                    savedProxyInfo = nil   // consumed on success
                }
            } catch {
                Logger.log("savedProxyInfo invalid, fallback to disable", level: .error)
                savedProxyInfo = nil   // corrupted; clear to avoid repeated failure
                guard await sendDisableProxy() else { return false }
            }
        } else {
            guard await sendDisableProxy() else { return false }
        }
        runtimeState.systemProxyActive = false
        return true
    }

    private func sendDisableProxy() async -> Bool {
        let message = ProxyConfigHelperMessages.DisableProxy(filterInterface: Settings.filterInterface)
        do {
            if let error = try await PrivilegedHelperManager.shared.request(message) {
                Logger.log("disableSystemProxy \(error)", level: .error)
                return false
            }
            return true
        } catch {
            Logger.log("disableSystemProxy failed: \(error)", level: .error)
            return false
        }
    }

    // MARK: - TUN Helpers

    private func reconcileTun() async {
        guard !suspendState.isSuspended, !isApplyingUserTunChange else { return }

        if userIntent.tunOverridden {
            if userIntent.tunEnabled {
                _ = await enableTun()
            } else {
                _ = await disableTun()
            }
        }
    }

    @discardableResult
    private func enableTun(reportFailure: Bool = false, userRequest: UInt64? = nil,
                           isRecovery: Bool = false) async -> Bool {
        let controllerID = RemoteControlManager.selectConfig?.uuid
        if await SSIDSuspendTool.shared.shouldSuspend() {
            Logger.log("not enableTun due to ssid in disabled list", level: .info)
            return false
        }
        guard controllerID == RemoteControlManager.selectConfig?.uuid,
              userRequest.map({ $0 == tunUserGeneration }) ?? !isApplyingUserTunChange
        else { return false }
        return await applyTunOnKernel(enabled: true, reportFailure: reportFailure, isRecovery: isRecovery)
    }

    @discardableResult
    private func disableTun(reportFailure: Bool = false, isRecovery: Bool = false) async -> Bool {
        await applyTunOnKernel(enabled: false, reportFailure: reportFailure, isRecovery: isRecovery)
    }

    /// Single point that drives every regular TUN state change.
    @discardableResult
    private func applyTunOnKernel(enabled: Bool, reportFailure: Bool,
                                  isRecovery: Bool = false, dnsOnly: Bool = false) async -> Bool {
        guard ExitManager.shared.quitState == .idle else { return false }
        tunApplyGeneration &+= 1
        let generation = tunApplyGeneration
        let controllerID = RemoteControlManager.selectConfig?.uuid
        let recoverySession = isRecovery ? ApiRequestTransport.LocalCoreSession.current : nil
        let previous = pendingTunApply
        let task = Task { @MainActor in
            _ = await previous?.value
            return await self.performTunChange(enabled: enabled, reportFailure: reportFailure,
                                               generation: generation, controllerID: controllerID,
                                               recoverySession: recoverySession, dnsOnly: dnsOnly)
        }
        pendingTunApply = task
        let result = await task.value
        if generation == tunApplyGeneration {
            pendingTunApply = nil
        }
        return result && generation == tunApplyGeneration
    }

    private func performTunChange(
        enabled: Bool, reportFailure: Bool, generation: UInt64, controllerID: String?,
        recoverySession: ApiRequestTransport.LocalCoreSession?, dnsOnly: Bool
    ) async -> Bool {
        func isCurrent() -> Bool {
            generation == tunApplyGeneration && ExitManager.shared.quitState == .idle &&
                controllerID == RemoteControlManager.selectConfig?.uuid &&
                (recoverySession.map { $0 == ApiRequestTransport.LocalCoreSession.current &&
                    controllerID == nil && !isUserProxyChangeInFlight &&
                    !ConfigReloadManager.shared.hasPendingConfigOperation } ?? true)
        }
        guard isCurrent() else { return false }
        Logger.log("applyTunOnKernel enabled=\(enabled) generation=\(generation)")
        let result: ApiRequest.TunUpdateResult
        if dnsOnly {
            result = .confirmed
        } else {
            result = await ApiRequest.updateTun(enable: enabled, requiresLocalCore: controllerID == nil,
                                                timeout: recoverySession == nil ? nil : .seconds(8))
        }
        guard isCurrent() else { return false }
        if recoverySession != nil, result != .confirmed {
            // A failed automatic disable must not restore DNS while TUN may
            // still be active. The normal explicit shutdown path is unchanged.
            return false
        }
        // For an automatic repair, ensure the actual state/device still
        // matches before making a DNS write; dnsOnly must never PATCH TUN.
        if let recoverySession, enabled || dnsOnly {
            guard let config = await ApiRequest.localListenerConfig(in: recoverySession),
                  config.tun.enable == enabled,
                  !enabled || !NetworkChangeNotifier.knownTunInterfaceIsMissing(config.tun.device),
                  isCurrent() else {
                Logger.log("Network recovery: TUN state/device could not be verified", level: .warning)
                return false
            }
        }
        if case .mismatch(let actual) = result {
            runtimeState.tunActive = actual
        }
        if reportFailure {
            reportTunFailure(result, enabling: enabled)
        }
        // Never override DNS unless the kernel confirms TUN is enabled.
        // On disable, still try to restore DNS even when the kernel is gone.
        guard !enabled || result == .confirmed else { return false }
        // A remote controller does not own DNS settings on this Mac.
        if controllerID != nil {
            guard result == .confirmed else { return false }
            runtimeState.tunActive = enabled
            return true
        }
        // This helper message only controls the system DNS override.
        // Keeping system DNS does not switch off TUN in Mihomo.
        let replaceSystemDNS = enabled && !ConfigManager.keepSystemDNSWithTun
        do {
            try await PrivilegedHelperManager.shared.request(
                ProxyConfigHelperMessages.UpdateTun(state: replaceSystemDNS, dns: ConfigManager.metaTunDNS))
            Logger.log("UpdateTun DNS override: \(replaceSystemDNS)")
        } catch {
            Logger.log("UpdateTun DNS override failed: \(error.localizedDescription)", level: .warning)
        }
        // The runtime flag describes the kernel, not whether XPC answered.
        guard isCurrent(), result == .confirmed else { return false }
        runtimeState.tunActive = enabled
        return true
    }

    private func reportTunFailure(_ result: ApiRequest.TunUpdateResult, enabling: Bool) {
        let message: String
        switch result {
        case .confirmed:
            return
        case .requestFailed:
            message = NSLocalizedString("Could not send the TUN change to Mihomo. Check that the core is running.", comment: "")
        case .unconfirmed:
            message = NSLocalizedString("Mihomo accepted the request, but the TUN state could not be verified.", comment: "")
        case .mismatch:
            message = enabling
                ? NSLocalizedString("Mihomo did not start the TUN interface. Check the core log for details.", comment: "")
                : NSLocalizedString("Mihomo still reports TUN enabled. Check the core log for details.", comment: "")
        }
        UserNotificationCenter.shared.post(
            title: NSLocalizedString("TUN state could not be changed", comment: ""),
            info: message,
            identifier: "tunStateVerification",
            notiOnly: false
        )
    }

    func disableTunForTermination() async {
        tunApplyGeneration += 1
        Logger.log("disableTunForTermination, generation \(tunApplyGeneration)")
        do {
            try await PrivilegedHelperManager.shared.request(
                ProxyConfigHelperMessages.UpdateTun(state: false, dns: ConfigManager.metaTunDNS))
            Logger.log("UpdateTun(false) done")
        } catch {
            Logger.log("UpdateTun(false) failed: \(error.localizedDescription)", level: .warning)
        }
        runtimeState.tunActive = false
        Logger.log("tunActive reset to false")
    }

    // MARK: - Port Change

    /// Redirect only a system proxy already owned by this local core. Do not
    /// take over settings written by another app during the listener change.
    func moveOwnedSystemProxy(from oldConfig: ClashConfig, to newConfig: ClashConfig) async -> Bool {
        guard oldConfig.usedHttpPort != newConfig.usedHttpPort ||
                oldConfig.usedSocksPort != newConfig.usedSocksPort else { return true }
        guard userIntent.systemProxyEnabled, !suspendState.isSuspended,
              NetworkChangeNotifier.isCurrentSystemSetToClash(for: oldConfig),
              !newConfig.listenerExcludesLocalIPv4,
              newConfig.usedHttpPort > 0 || newConfig.usedSocksPort > 0 else { return false }
        if await setAndVerifySystemProxyPorts(newConfig) { return true }
        // A helper write can partially succeed. Restore only settings still
        // matching our attempted system proxy, never a different app's.
        if NetworkChangeNotifier.isCurrentSystemSetToClash(for: newConfig, looser: true) {
            _ = await setAndVerifySystemProxyPorts(oldConfig)
        }
        return false
    }

    private func setAndVerifySystemProxyPorts(_ config: ClashConfig) async -> Bool {
        do {
            let message = ProxyConfigHelperMessages.EnableProxy(
                port: config.usedHttpPort,
                socksPort: config.usedSocksPort,
                pac: nil,
                filterInterface: Settings.filterInterface,
                ignoreList: Settings.proxyIgnoreList
            )
            guard try await PrivilegedHelperManager.shared.request(message) == nil else { return false }
            // The system's dynamic-store notification can lag the helper's reply.
            for _ in 0..<5 {
                if NetworkChangeNotifier.isCurrentSystemSetToClash(for: config) { return true }
                try? await Task.sleep(seconds: 0.1)
            }
            return false
        } catch {
            Logger.log("Could not update system proxy listener ports: \(error)", level: .error)
            return false
        }
    }

    func updateProxyPortsIfNeeded(oldConfig: ClashConfig?, newConfig: ClashConfig) async {
        guard RemoteControlManager.selectConfig == nil,
              !AppDelegate.shared.isRecoveringNetwork,
              ConfigManager.shared.currentConfigControllerID == nil,
              let current = ConfigManager.shared.currentConfig,
              current.usedHttpPort == newConfig.usedHttpPort,
              current.usedSocksPort == newConfig.usedSocksPort,
              oldConfig?.usedHttpPort != newConfig.usedHttpPort ||
                oldConfig?.usedSocksPort != newConfig.usedSocksPort else { return }

        Logger.log("port config updated,new: \(newConfig.usedHttpPort),\(newConfig.usedSocksPort)")
        guard userIntent.systemProxyEnabled && runtimeState.systemProxyActive,
              !NetworkChangeNotifier.isCurrentSystemSetToClash(for: newConfig) else { return }

        _ = await enableSystemProxy()
    }

    // MARK: - External Change (System proxy changed by another app)

    func handleSystemProxySettingChanged() async {
        syncSystemProxyState()
        // No auto-recovery: the user resolves through the menu (shows .mixed).
    }

    // MARK: - Termination

    func restoreOwnedProxiesForTermination() async {
        guard let config = ConfigManager.shared.lastLocalConfig else { return }
        do {
            let savedInfo = try ProxyConfigHelperPropertyList(
                Settings.disableRestoreProxy ? [:] : (savedProxyInfo ?? [:]))
            let message = ProxyConfigHelperMessages.RestoreOwnedProxyOnExit(
                currentPort: config.usedHttpPort,
                socksPort: config.usedSocksPort,
                info: savedInfo,
                filterInterface: Settings.filterInterface,
                ignoreList: Settings.proxyIgnoreList)
            if let error = try await PrivilegedHelperManager.shared.request(message) {
                Logger.log("restoreOwnedProxiesForTermination failed: \(error)", level: .error)
            }
        } catch {
            // Never fall back to unconditional disabling, including on older helpers.
            Logger.log("restoreOwnedProxiesForTermination failed: \(error)", level: .error)
        }
    }

    // MARK: - Private

    private func notifyStateChanged() {
        stateDidChange.accept(state)
        runtimeTunActive = runtimeState.tunActive
    }

}
