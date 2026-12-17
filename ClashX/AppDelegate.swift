//
//  AppDelegate.swift
//  ClashX
//
//  Created by CYC on 2018/6/10.
//  Copyright © 2018年 yichengchen. All rights reserved.
//

import Cocoa
import RxCocoa
import RxSwift
import Sparkle
import SwiftyJSON
import Yams

@main
class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var statusItem: NSStatusItem!
    @MainActor private var isSwitchingProxyMode = false
    @MainActor private var configMenuGeneration: UInt64 = 0
    @MainActor private var statusMenuOpenRefresh: Task<Void, Never>?
    @MainActor private var statusMenuIsTracking = false
    @MainActor private var lastStatusMenuPadding: Bool?
    @MainActor private var statusMenuInitialized = false
    @MainActor private var pendingDashboardTab: SidebarItem?
    @MainActor private var systemProxyMenuUpdateInFlight = false
    @MainActor private var allowLanMenuUpdateInFlight = false

    @IBOutlet var statusMenu: NSMenu!
    @IBOutlet var proxySettingMenuItem: NSMenuItem!
    @IBOutlet var autoStartMenuItem: NSMenuItem!

    @IBOutlet var proxyModeGlobalMenuItem: NSMenuItem!
    @IBOutlet var proxyModeDirectMenuItem: NSMenuItem!
    @IBOutlet var proxyModeRuleMenuItem: NSMenuItem!
    @IBOutlet var allowFromLanMenuItem: NSMenuItem!

    @IBOutlet var proxyModeMenuItem: NSMenuItem!
    @IBOutlet var showNetSpeedIndicatorMenuItem: NSMenuItem!
    @MainActor private lazy var hideStatusBarIconMenuItem: NSMenuItem = {
        let item = NSMenuItem(
            title: NSLocalizedString("Hide Status Bar Icon", comment: "Hide the status-bar logo while network speeds are visible"),
            action: #selector(toggleStatusBarIconWithSpeed(_:)),
            keyEquivalent: "")
        item.target = self
        return item
    }()
    @IBOutlet var dashboardMenuItem: NSMenuItem!
    @IBOutlet var separatorLineTop: NSMenuItem!
    @IBOutlet var sepatatorLineEndProxySelect: NSMenuItem!
    @IBOutlet var configSeparatorLine: NSMenuItem!
    @IBOutlet var logLevelMenuItem: NSMenuItem!
    @IBOutlet var httpPortMenuItem: NSMenuItem!
    @IBOutlet var socksPortMenuItem: NSMenuItem!
    @IBOutlet var apiPortMenuItem: NSMenuItem!
    @IBOutlet var ipMenuItem: NSMenuItem!
    @IBOutlet var remoteConfigAutoupdateMenuItem: NSMenuItem!
    @IBOutlet var copyExportCommandMenuItem: NSMenuItem!
    @IBOutlet var copyExportCommandExternalMenuItem: NSMenuItem!
    @IBOutlet var externalControlSeparator: NSMenuItem!
    @IBOutlet var connectionsMenuItem: NSMenuItem!

    @IBOutlet var tunModeMenuItem: NSMenuItem!

    @IBOutlet var proxyProvidersMenu: NSMenu!
    @IBOutlet var ruleProvidersMenu: NSMenu!
    @IBOutlet var proxyProvidersMenuItem: NSMenuItem!
    @IBOutlet var ruleProvidersMenuItem: NSMenuItem!
    @IBOutlet var snifferMenuItem: NSMenuItem!
    @IBOutlet var flushFakeipCacheMenuItem: NSMenuItem!
    @IBOutlet var updaterController: SPUStandardUpdaterController?

    var disposeBag = DisposeBag()
    var statusItemView: StatusItemViewProtocol!

    let clashProcess = ClashProcess()
    let clashStatusTool = ClashStatusTool()

    func applicationWillFinishLaunching(_ notification: Notification) {
        Logger.log("applicationWillFinishLaunching")

        signal(SIGPIPE, SIG_IGN)
        // crash recorder
        Task { await failLaunchProtect() }
        NSAppleEventManager.shared()
            .setEventHandler(self,
                             andSelector: #selector(handleURL(event:reply:)),
                             forEventClass: AEEventClass(kInternetEventClass),
                             andEventID: AEEventID(kAEGetURL))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Logger.shared.setupLogSession()
        Logger.log("———————————————————————————————————————————————————————————")
        Logger.log("———————————————applicationDidFinishLaunching———————————————")
        Logger.log("———————————————————————————————————————————————————————————")
        Logger.log("Appversion: \(AppVersionUtil.currentVersion) \(AppVersionUtil.currentBuild)")
        ProcessInfo.processInfo.disableSuddenTermination()
        StatusItemView.suppressStatusBarTilingConstraintUpdates()
        Task { @MainActor in
            // setup menu item first
            statusItemView = await StatusItemView.create()
            statusItem = statusItemView.statusItem
            statusMenu.delegate = self
            setupStatusMenuItemData()
            // Helper authorization and core setup can suspend here. Keep
            // Settings, Logs and Quit reachable while they are pending.
            statusItem.menu = statusMenu

            await self.postFinishLaunching()
        }
    }

    @MainActor
    func postFinishLaunching() async {
        Logger.log("postFinishLaunching")
        defer {
            statusMenuInitialized = true
            showPendingSubscriptionImport()
            if let tab = pendingDashboardTab, ExitManager.shared.quitState == .idle {
                pendingDashboardTab = nil
                DashboardManager.shared.showNativePage(tab)
            }
            Task { @MainActor in
                try? await Task.sleep(seconds: 8)
                self.checkMenuIconVisable()
            }
        }
        if #unavailable(macOS 10.15) {
            // dashboard is not support in macOS 10.15 below
            self.dashboardMenuItem.isHidden = true
            self.connectionsMenuItem.isHidden = true
        }
        await AppVersionUtil.showUpgradeAlert()
        ICloudManager.shared.setup()

        if WebPortalManager.hasWebProtal {
            WebPortalManager.shared.addWebProtalMenuItem(&statusMenu)
        }
		
        // install proxy helper
        _ = ClashResourceManager.check()
        await PrivilegedHelperManager.shared.checkInstall()
        ConfigFileManager.copySampleConfigIfNeed()

        // claer not existed selected model
        await ConfigReloadManager.shared.removeUnExistProxyGroups()
        setupData()

        await ConfigReloadManager.shared.updateLoggingLevel(menuItems: logLevelMenuItem.submenu?.items ?? [])

        // start watch config file change
        await ConfigManager.watchCurrentConfigFile()

        await RemoteConfigManager.shared.autoUpdateCheckIfNeeded()

        setupNetworkNotifier()
        registCrashLogger()
        KeyboardShortCutManager.setup()
        await RemoteControlManager.setupMenuItem(separator: externalControlSeparator)
    }

    
    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        switch ExitManager.shared.quitState {
        case .done:
            Logger.log("quit state done, terminate now")
            return .terminateNow
        case .cleaning:
            Logger.log("quit in progress, ignore this terminate request")
            return .terminateCancel
        case .idle:
            Logger.log("quit state idle, start cleanup")
            Task { @MainActor in
                let decision = await ExitManager.shared.handleShouldTerminate()
                if decision == .terminateNow {
                    Logger.log("cleanup finished, re-terminate")
                    NSApp.terminate(nil)
                }
            }
            return .terminateCancel
        }
    }

    func applicationWillTerminate(_ aNotification: Notification) {
        NetworkChangeNotifier.stop()
            Task {
            await ExitManager.shared.handleWillTerminate()
        }
    }

    func checkMenuIconVisable() {
        guard let button = statusItem.button else { assertionFailure(); return }
        guard let window = button.window else { assertionFailure(); return }
        let buttonRect = button.convert(button.bounds, to: nil)
        let onScreenRect = window.convertToScreen(buttonRect)
        var leftScreenX: CGFloat = 0
        for screen in NSScreen.screens where screen.frame.origin.x < leftScreenX {
            leftScreenX = screen.frame.origin.x
        }
        let isMenuIconHidden = onScreenRect.midX < leftScreenX

        var isCoverdByNotch = false
        if #available(macOS 12, *), NSScreen.screens.count == 1, let screen = NSScreen.screens.first, let leftArea = screen.auxiliaryTopLeftArea, let rightArea = screen.auxiliaryTopRightArea {
            if onScreenRect.minX > leftArea.maxX, onScreenRect.maxX < rightArea.minX {
                isCoverdByNotch = true
            }
        }

        Logger.log("checkMenuIconVisable: \(onScreenRect) \(leftScreenX), hidden: \(isMenuIconHidden), coverd by notch:\(isCoverdByNotch)")

        if isMenuIconHidden || isCoverdByNotch, !Settings.disableMenubarNotice {
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("The status icon is coverd or hide by other app.", comment: "")
            alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Never show again", comment: ""))
            if alert.runModal() == .alertSecondButtonReturn {
                Settings.disableMenubarNotice = true
            }
        }
    }

    @MainActor
    func setupStatusMenuItemData() {
        installConnectionPolicyMenuItem()
        if let menu = showNetSpeedIndicatorMenuItem.menu,
           let index = menu.items.firstIndex(of: showNetSpeedIndicatorMenuItem),
           hideStatusBarIconMenuItem.menu == nil {
            menu.insertItem(hideStatusBarIconMenuItem, at: index + 1)
        }
        hideStatusBarIconMenuItem.state = Settings.hideStatusBarIconWithSpeed ? .on : .off

        ConfigManager.shared
            .showNetSpeedIndicatorObservable
            .bind { [weak self] show in
                guard let self = self else { return }
                self.showNetSpeedIndicatorMenuItem.state = (show ?? true) ? .on : .off
                self.statusItemView.setSpeedVisible(show ?? true)
                self.hideStatusBarIconMenuItem.isEnabled = show ?? true
            }.disposed(by: disposeBag)

        statusItemView.updateViewStatus(enableProxy: ProxyManager.shared.isIconActive)
    }

    private func menuState(forSystemProxy state: ProxyManager.StateSnapshot) -> NSControl.StateValue {
        if state.suspend.isSuspended {
            return state.runtime.systemProxyActive ? .on : .mixed
        }
        if state.runtime.systemProxySetByOther {
            return .mixed
        }
        return state.intent.systemProxyEnabled ? .on : .off
    }

    private func menuState(forTun state: ProxyManager.StateSnapshot) -> NSControl.StateValue {
        if state.suspend.isSuspended && !state.runtime.tunActive {
            return .mixed
        }
        if state.intent.tunOverridden && state.intent.tunEnabled != state.runtime.tunActive {
            return .mixed
        }
        return state.runtime.tunActive ? .on : .off
    }

	
    func setupData() {
        ConfigManager.shared
            .showNetSpeedIndicatorObservable.skip(1)
            .bind { _ in
                Task { @MainActor in
                    ApiRequest.shared.resetStreamApi(for: .traffic)
                }
            }.disposed(by: disposeBag)

        ProxyManager.shared
            .stateDidChange
            .asObservable()
            .distinctUntilChanged()
            .observe(on: MainScheduler.instance)
            .subscribe { [weak self] state in
                guard let self = self else { return }
                Task { @MainActor in
                    self.proxySettingMenuItem.state = self.menuState(forSystemProxy: state)
                    self.tunModeMenuItem.state = self.menuState(forTun: state)
                    self.statusItemView.updateViewStatus(enableProxy: ProxyManager.shared.isIconActive)
                }
            }
            .disposed(by: disposeBag)

        let configObservable = ConfigManager.shared
            .currentConfigRelay
            .asObservable()
        Observable.zip(configObservable, configObservable.skip(1))
            .filter { _, new in return new != nil }
            .observe(on: MainScheduler.instance)
            .bind { [weak self] old, config in
                guard let self = self, let config = config else { return }
                self.proxyModeDirectMenuItem.state = .off
                self.proxyModeGlobalMenuItem.state = .off
                self.proxyModeRuleMenuItem.state = .off

                switch config.mode {
                case .direct: self.proxyModeDirectMenuItem.state = .on
                case .global: self.proxyModeGlobalMenuItem.state = .on
                case .rule: self.proxyModeRuleMenuItem.state = .on
                }
                self.allowFromLanMenuItem.state = config.allowLan ? .on : .off

                self.proxyModeMenuItem.title = "\(NSLocalizedString("Proxy Mode", comment: "")) (\(config.mode.name))"

                Task {
                    await ProxyManager.shared.updateProxyPortsIfNeeded(oldConfig: old, newConfig: config)
                }

                self.httpPortMenuItem.title = "Http Port: \(config.usedHttpPort)"
                self.socksPortMenuItem.title = "Socks Port: \(config.usedSocksPort)"
                self.apiPortMenuItem.title = "Api Port: \(ConfigManager.shared.apiPort)"
                self.ipMenuItem.title = "IP: \(NetworkChangeNotifier.getPrimaryIPAddress() ?? "")"

                if RemoteControlManager.selectConfig == nil {
                    Task {
                        await self.clashStatusTool.checkPortConfig(cfg: config)
                    }
                }

                self.snifferMenuItem.state = config.sniffing ? .on : .off
            }.disposed(by: disposeBag)
		
		if !PrivilegedHelperManager.shared.isHelperCheckFinishedRelay.value {
			proxySettingMenuItem.target = nil
			tunModeMenuItem.target = nil
			PrivilegedHelperManager.shared.isHelperCheckFinishedRelay
				.filter({$0})
				.take(1)
				.observe(on: MainScheduler.instance)
				.subscribe { [weak self] _ in
					guard let self = self else { return }
					self.proxySettingMenuItem.target = self
					self.tunModeMenuItem.target = self
                    Task {
                        await self.startProxyCore()
                    }
				}.disposed(by: disposeBag)
		} else {
			self.proxySettingMenuItem.target = self
			self.tunModeMenuItem.target = self
            Task {
                await startProxyCore()
            }
		}

        LaunchAtLogin.shared
            .isLaunchAtLoginEnabledRelay
            .asObservable()
            .subscribe(onNext: { [weak self] enable in
                guard let self = self else { return }
                self.autoStartMenuItem.state = enable ? .on : .off
            }).disposed(by: disposeBag)

        remoteConfigAutoupdateMenuItem.state = RemoteConfigManager.autoUpdateEnable ? .on : .off

    }

    @MainActor
    func setupNetworkNotifier() {
        Task { @MainActor in
            try? await Task.sleep(seconds: 5)
            NetworkChangeNotifier.start()
        }

        NotificationCenter
            .default
            .rx
            .notification(.systemNetworkStatusDidChange)
            .observe(on: MainScheduler.instance)
            .delay(.milliseconds(200), scheduler: MainScheduler.instance)
            .bind { _ in
                guard NetworkChangeNotifier.getPrimaryInterface() != nil else { return }
                Task { @MainActor in
                    await ProxyManager.shared.handleSystemProxySettingChanged()
                    let state = ProxyManager.shared.state
                    if state.suspend.isSuspended {
                        let (http, https, socks) = NetworkChangeNotifier.currentSystemProxySetting()
                        if http == 0 && https == 0 && socks == 0 {
                            Logger.log("Proxy paused!")
                            return
                        }
                    }
                    if state.runtime.systemProxySetByOther {
                        let proxiesSetting = NetworkChangeNotifier.getRawProxySetting()
                        Logger.log("Proxy changed by other process!, current:\(proxiesSetting), is Interface Set: \(NetworkChangeNotifier.hasInterfaceProxySetToClash())", level: .warning)
                    }
                }
            }.disposed(by: disposeBag)

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(resetProxySettingOnWakeupFromSleep),
            name: NSWorkspace.didWakeNotification, object: nil
        )

        ProxyHealthCheckManager.shared.setupHealthCheckOnIPAddressChange(disposeBag: disposeBag)

        ProxyManager.shared
            .stateDidChange
            .asObservable()
            .map { $0.runtime.systemProxySetByOther }
            .distinctUntilChanged()
            .filter { $0 }
            .filter { _ in !ProxyManager.shared.state.suspend.isSuspended }
            .bind { _ in
                let rawProxy = NetworkChangeNotifier.getRawProxySetting()
                Logger.log("proxy changed to no clashX setting: \(rawProxy)", level: .warning)
                UserNotificationCenter.shared.postProxyChangeByOtherAppNotice()
            }.disposed(by: disposeBag)

        ConfigReloadManager.shared.setupRemoteControlStreamResetOnIPAddressChange(disposeBag: disposeBag)
    }

    func updateProxyList(withMenus menus: [NSMenuItem]) {
        let startIndex = statusMenu.items.firstIndex(of: separatorLineTop)! + 1
        let endIndex = statusMenu.items.firstIndex(of: sepatatorLineEndProxySelect)!
        sepatatorLineEndProxySelect.isHidden = menus.isEmpty
        for _ in 0 ..< endIndex - startIndex {
            statusMenu.removeItem(at: startIndex)
        }
        for each in menus {
            statusMenu.insertItem(each, at: startIndex)
        }
    }

    @MainActor
    func updateConfigFiles() async {
        guard let menu = configSeparatorLine.menu else { return }
        configMenuGeneration &+= 1
        let generation = configMenuGeneration
        let usesICloud = ICloudManager.shared.useICloudRelay.value
        let items = await MenuItemFactory.generateSwitchConfigMenuItems()
        // iCloud enumeration can finish after a newer menu refresh.
        guard generation == configMenuGeneration,
              usesICloud == ICloudManager.shared.useICloudRelay.value,
              configSeparatorLine.menu === menu,
              let separatorIndex = menu.items.firstIndex(of: configSeparatorLine) else { return }
        Self.refreshConfigMenu(menu, before: separatorIndex, with: items)
    }

    @MainActor
    private static func refreshConfigMenu(_ menu: NSMenu, before separatorIndex: Int, with items: [NSMenuItem]) {
        let existing = menu.items.prefix(separatorIndex)
        if existing.count == items.count,
           zip(existing, items).allSatisfy({ $0.0.title == $0.1.title }) {
            // Preserve item identity and hover tracking when only selection changed.
            for (current, refreshed) in zip(existing, items) where current.state != refreshed.state {
                current.state = refreshed.state
            }
            return
        }
        for _ in 0..<separatorIndex {
            menu.removeItem(at: 0)
        }
        for (index, item) in items.enumerated() {
            menu.insertItem(item, at: index)
        }
    }

    @objc func resetProxySettingOnWakeupFromSleep() {
        Task {
            await ProxyManager.shared.reconcileState()
        }
    }
}

// MARK: Meta Core

extension AppDelegate: ClashProcessDelegate {
	
    @MainActor
    func startProxyCore() async {
        guard !ConfigManager.shared.kernelState.isOperational else { return }
        await clashProcess.startIfNeeded(delegate: self)
	}
	
    func clashProcess(_ process: ClashProcess, retryAfterLaunchPathError message: String) async -> Bool {
        let alert = NSAlert()
        alert.messageText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("Retry", comment: "Retry starting the Clash core"))
        alert.addButton(withTitle: NSLocalizedString("Quit", comment: ""))
        if alert.runModal() == .alertFirstButtonReturn {
            return true
        }
        ExitManager.shared.requestQuit(force: true)
        return false
    }

    func clashProcess(_ process: ClashProcess, didStartWith server: MetaServer) async {
		let port = server.externalController.components(separatedBy: ":").last ?? "9090"
		ConfigManager.shared.apiPort = port
		ConfigManager.shared.apiSecret = server.secret
		ConfigManager.shared.kernelState = .running
		proxyModeMenuItem.isEnabled = true
		dashboardMenuItem.isEnabled = true
	}
	
    func clashProcessDidUpdateConfig(_ process: ClashProcess) async {
        await ConfigReloadManager.shared.handleClashConfigUpdated(isInitialApply: true)
	}
	
    func clashProcess(_ process: ClashProcess, didFailToStartWith error: Error) async {
		let unc = UserNotificationCenter.shared
        switch error {
        case StartMetaError.pushConfigFailed:
			ConfigManager.shared.kernelState = .running
            proxyModeMenuItem.isEnabled = true
        default:
			ConfigManager.shared.kernelState = .failedToStart
            proxyModeMenuItem.isEnabled = false
        }

		switch error {
		case StartMetaError.configMissing:
			unc.postConfigErrorNotice(msg: "Can't find config.")
		case StartMetaError.remoteConfigMissing:
			unc.postConfigErrorNotice(msg: "Can't find remote config.")
		case StartMetaError.helperNotFound:
			unc.postMetaErrorNotice(msg: "Can't connect to helper.")
		case StartMetaError.startMetaFailed(let s):
			unc.postMetaErrorNotice(msg: s)
		case StartMetaError.pushConfigFailed(let s):
			unc.postConfigErrorNotice(msg: s)
		default:
			unc.postMetaErrorNotice(msg: "Unknown Error.")
		}
	}
}

// MARK: Main actions

extension AppDelegate {
    @IBAction func actionDashboard(_ sender: NSMenuItem?) {
		DashboardManager.shared.show(sender)
    }

    @IBAction func actionAllowFromLan(_ sender: NSMenuItem) {
        Task { @MainActor in
            guard !allowLanMenuUpdateInFlight else { return }
            allowLanMenuUpdateInFlight = true
            sender.isEnabled = false
            defer {
                allowLanMenuUpdateInFlight = false
                sender.isEnabled = true
            }
            let requested = sender.state != .on
            _ = await ConfigReloadManager.shared.setAllowLan(requested)
        }
    }

    @IBAction func actionStartAtLogin(_ sender: NSMenuItem) {
        LaunchAtLogin.shared.isEnabled = !LaunchAtLogin.shared.isEnabled
    }

    @IBAction func actionSwitchProxyMode(_ sender: NSMenuItem) {
        let mode: ClashProxyMode
        switch sender {
        case proxyModeGlobalMenuItem:
            mode = .global
        case proxyModeDirectMenuItem:
            mode = .direct
        case proxyModeRuleMenuItem:
            mode = .rule
        default:
            return
        }
        Task {
            await switchProxyMode(mode: mode)
        }
    }

    @MainActor
    @discardableResult
    func switchProxyMode(mode: ClashProxyMode) async -> Bool {
        guard !isSwitchingProxyMode else { return false }
        isSwitchingProxyMode = true
        defer { isSwitchingProxyMode = false }

        guard await ApiRequest.updateOutBoundMode(mode: mode) else { return false }
        ConfigOverride.shared.mode = mode
        if let config = ConfigManager.shared.currentConfig?.copy() {
            config.mode = mode
            ConfigManager.shared.currentConfig = config
        }
        await MenuItemFactory.recreateProxyMenuItems()
        return true
    }

    @IBAction func actionShowNetSpeedIndicator(_ sender: NSMenuItem) {
        ConfigManager.shared.showNetSpeedIndicator = !(sender.state == .on)
    }

    @MainActor
    @objc private func toggleStatusBarIconWithSpeed(_ sender: NSMenuItem) {
        guard ConfigManager.shared.showNetSpeedIndicator else { return }
        Settings.hideStatusBarIconWithSpeed.toggle()
        sender.state = Settings.hideStatusBarIconWithSpeed ? .on : .off
        statusItemView.setIconHiddenWithSpeed(Settings.hideStatusBarIconWithSpeed)
    }

    @IBAction func actionSetSystemProxy(_ sender: Any?) {
        Task { @MainActor in
            await changeSystemProxyFromMenu()
        }
    }

    @MainActor
    private func changeSystemProxyFromMenu() async {
        guard statusMenuInitialized, !systemProxyMenuUpdateInFlight,
              let item = proxySettingMenuItem else { return }
        let enable = item.state != .on
        let originalTitle = item.title
        systemProxyMenuUpdateInFlight = true
        item.title = NSLocalizedString("Changing system proxy…", comment: "")
        item.isEnabled = false
        defer {
            systemProxyMenuUpdateInFlight = false
            item.title = originalTitle
            item.state = menuState(forSystemProxy: ProxyManager.shared.state)
            item.isEnabled = true
        }
        await ProxyManager.shared.setSystemProxyEnabled(enable)
    }

    @IBAction func actionCopyExportCommand(_ sender: NSMenuItem) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let port = ConfigManager.shared.currentConfig?.usedHttpPort ?? 0
        let socksport = ConfigManager.shared.currentConfig?.usedSocksPort ?? 0
        let localhost = "127.0.0.1"
        let isLocalhostCopy = sender == copyExportCommandMenuItem
        let ip = isLocalhostCopy ? localhost :
            NetworkChangeNotifier.getPrimaryIPAddress() ?? localhost
        pasteboard.setString("export https_proxy=http://\(ip):\(port) http_proxy=http://\(ip):\(port) all_proxy=socks5://\(ip):\(socksport)", forType: .string)
    }

    @IBAction func actionSpeedTest(_ sender: Any) {
		Task {
			await ProxyHealthCheckManager.shared.runSpeedTest()
        }
    }

    @IBAction func actionUpdateExternalResource(_ sender: Any) {
        Task {
            await UpdateExternalResourceAction.run()
        }
    }

    @IBAction func actionQuit(_ sender: Any) {
        let forceQuit = NSEvent.modifierFlags.contains(.option)
        Task {
            ExitManager.shared.requestQuit(force: forceQuit)
        }
    }

    @IBAction func actionMoreSetting(_ sender: Any) {
        ClashWindowController<SettingTabViewController>.create().showWindow(sender)
    }
}

// MARK: Streaming Info

extension AppDelegate: ApiRequestStreamDelegate {
	func didUpdateMemory(memory: Int64) async {
		
	}
	
	func streamStatusChanged() async {
        await MainActor.run {
            let isRunning = ConfigManager.shared.kernelState.isOperational
            if !isRunning {
                statusItemView.updateViewStatus(enableProxy: false)
            } else {
                statusItemView.updateViewStatus(enableProxy: ProxyManager.shared.isIconActive)
            }
        }
	}
	
    func didUpdateTraffic(up: Int, down: Int) async {
        await MainActor.run {
            statusItemView.updateSpeedLabel(up: up, down: down)
        }
    }

    func didGetLog(log: String, level: String) async {
        Logger.logCore(log, level: ClashLogLevel(rawValue: level) ?? .unknow)
    }
}

// MARK: Help actions

extension AppDelegate {
    @IBAction func actionShowLog(_ sender: Any?) {
        NSWorkspace.shared.openFilePath(Logger.shared.logFilePath())
    }
}

// MARK: Config actions

extension AppDelegate {
    @IBAction func openConfigFolder(_ sender: Any) {
        Task { @MainActor in
            await ConfigFileManager.shared.openConfigFolder()
        }
    }

    @IBAction func actionUpdateConfig(_ sender: AnyObject) {
        Task {
            await ConfigReloadManager.shared.updateConfig(diagnoseTunDNS: true)
        }
    }

    @IBAction func actionSetLogLevel(_ sender: NSMenuItem) {
        let level = ClashLogLevel(rawValue: sender.title.lowercased()) ?? .unknow
        ConfigOverride.shared.logLevel = level
        Task { @MainActor in
            await ConfigReloadManager.shared.updateLoggingLevel(menuItems: logLevelMenuItem.submenu?.items ?? [])
            ConfigReloadManager.shared.resetStreamApi()
        }
    }

    @IBAction func actionAutoUpdateRemoteConfig(_ sender: NSMenuItem) {
        RemoteConfigManager.autoUpdateEnable.toggle()
        sender.state = RemoteConfigManager.autoUpdateEnable ? .on : .off
    }

    @IBAction func actionUpdateRemoteConfig(_ sender: Any) {
        Task {
            await RemoteConfigManager.shared.updateCheck(ignoreTimeLimit: true, showNotification: true)
        }
    }

    @IBAction func actionSetUpdateInterval(_ sender: Any) {
        RemoteConfigManager.showAdd()
    }

}


// MARK: Meta Menu

extension AppDelegate {
    @IBAction func actionSetTunMode(_ sender: NSMenuItem?) {
        // The saved preference may not have taken effect. A click toggles
        // the actual kernel state rather than flipping the saved preference.
        let enable = !ProxyManager.shared.runtimeState.tunActive
        tunModeMenuItem.isEnabled = false
        Task {
            await ProxyManager.shared.setTunEnabled(enable)
            tunModeMenuItem.isEnabled = true
        }
    }

    @IBAction func updateGEO(_ sender: NSMenuItem) {
        Task {
            _ = await ApiRequest.updateGEO()
        }
    }

    @IBAction func flushDNSCache(_ sender: NSMenuItem) {
        Task {
            await ApiRequest.flushDNSCache()
            try? await PrivilegedHelperManager.shared.request(ProxyConfigHelperMessages.FlushDnsCache())
        }
    }

    @IBAction func updateSniffing(_ sender: NSMenuItem) {
        let enable = sender.state != .on
        ConfigOverride.shared.snifferEnable = enable
        Task {
            await ApiRequest.updateSniffing(enable: enable)
            sender.state = enable ? .on : .off
        }
    }
}

// MARK: crash hanlder

extension AppDelegate {
    func registCrashLogger() {
        /*
        #if DEBUG
            return
        #else
            Task { @MainActor in
                try? await Task.sleep(seconds: 5)
                AppCenter.start(withAppSecret: "dce6e9a3-b6e3-4fd2-9f2d-35c767a99663", services: [
                    Analytics.self,
                    Crashes.self
                ])
            }

        #endif
         */
    }

    func failLaunchProtect() async {
        #if !DEBUG
            UserDefaults.standard.register(defaults: ["NSApplicationCrashOnExceptions": false])
            let defaults = UserDefaults.standard
            let key = "launch_fail_times"
            let previous = defaults.integer(forKey: key)
            let attempts = min(max(previous, 0), 4) + 1
            defaults.set(attempts, forKey: key)
            if attempts == 4 {
                // A short process lifetime is not proof that configuration is invalid.
                // Never move profiles, remove rule databases or reset preferences here.
                UserNotificationCenter.shared.post(
                    title: NSLocalizedString("Repeated short launches", comment: "Startup recovery notice title"),
                    info: NSLocalizedString("ClashX closed shortly after opening several times. Your configuration and settings were kept.", comment: "Startup recovery notice detail"),
                    identifier: "repeatedShortLaunches",
                    notiOnly: false
                )
            }
            Task {
                try? await Task.sleep(seconds: 5)
                defaults.set(0, forKey: key)
            }
        #endif
    }
}

// MARK: Memory

extension AppDelegate {
    func hasMenuSelected() -> Bool {
        if #available(macOS 11, *) {
            return statusMenu.items.contains { $0.state == .on }
        } else {
            return true
        }
    }
}

// MARK: App updates

extension AppDelegate: NSMenuItemValidation {
    // Sparkle uses the argument domain for temporary testing overrides. A setting
    // overridden for this process should not look like a writable menu option.
    private var updateChecksAreOverridden: Bool {
        let defaults = UserDefaults.standard
        return defaults.volatileDomain(forName: UserDefaults.argumentDomain)["SUEnableAutomaticChecks"] != nil ||
            defaults.objectIsForced(forKey: "SUEnableAutomaticChecks")
    }

    private var automaticInstallationIsOverridden: Bool {
        let defaults = UserDefaults.standard
        return defaults.volatileDomain(forName: UserDefaults.argumentDomain)["SUAutomaticallyUpdate"] != nil ||
            defaults.objectIsForced(forKey: "SUAutomaticallyUpdate")
    }

    @IBAction func toggleAutomaticAppUpdateChecks(_ sender: NSMenuItem) {
        guard let updater = updaterController?.updater, !updateChecksAreOverridden else { return }
        let enablesChecks = !updater.automaticallyChecksForUpdates
        if !enablesChecks, !automaticInstallationIsOverridden, updater.allowsAutomaticUpdates {
            // Clear the opt-in before disabling checks, while Sparkle still allows
            // writing this preference. Turning checks back on must not silently
            // re-enable automatic installation.
            updater.automaticallyDownloadsUpdates = false
        }
        updater.automaticallyChecksForUpdates = enablesChecks
        sender.state = updater.automaticallyChecksForUpdates ? .on : .off
    }

    @IBAction func toggleAutomaticAppUpdateInstallation(_ sender: NSMenuItem) {
        guard let updater = updaterController?.updater,
              updater.allowsAutomaticUpdates,
              !automaticInstallationIsOverridden else { return }
        updater.automaticallyDownloadsUpdates.toggle()
        sender.state = updater.automaticallyDownloadsUpdates ? .on : .off
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if !statusMenuInitialized {
            switch menuItem.action {
            case #selector(actionMoreSetting(_:)), #selector(actionShowLog(_:)), #selector(actionQuit(_:)):
                return true
            default:
                return false
            }
        }
        switch menuItem.action {
        case #selector(toggleStatusBarIconWithSpeed(_:)):
            return ConfigManager.shared.showNetSpeedIndicator
        case #selector(actionSetSystemProxy(_:)):
            return !systemProxyMenuUpdateInFlight
        case #selector(actionAllowFromLan(_:)):
            return !allowLanMenuUpdateInFlight
        case #selector(toggleAutomaticAppUpdateChecks(_:)):
            guard let updater = updaterController?.updater else { return false }
            menuItem.state = updater.automaticallyChecksForUpdates ? .on : .off
            return !updateChecksAreOverridden
        case #selector(toggleAutomaticAppUpdateInstallation(_:)):
            guard let updater = updaterController?.updater else { return false }
            menuItem.state = updater.automaticallyDownloadsUpdates ? .on : .off
            return updater.allowsAutomaticUpdates && !automaticInstallationIsOverridden
        case #selector(actionAutoUpdateRemoteConfig(_:)):
            menuItem.state = RemoteConfigManager.autoUpdateEnable ? .on : .off
            return true
        default:
            return true
        }
    }
}

// MARK: NSMenuDelegate

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusMenu, ConfigManager.shared.kernelState.isOperational else { return }
        let padding = hasMenuSelected()
        guard padding != lastStatusMenuPadding else { return }
        lastStatusMenuPadding = padding
        NotificationCenter.default.post(name: .proxyMeneViewShowLeftPadding,
                                        object: nil,
                                        userInfo: ["show": padding])
    }

    func menuWillOpen(_ menu: NSMenu) {
        // AppKit can validate repeatedly while a menu tracks, including after
        // we update rows ourselves. Only opening the status menu starts a read.
        guard menu === statusMenu, !statusMenuIsTracking else { return }
        statusMenuIsTracking = true
        guard statusMenuOpenRefresh == nil, ConfigManager.shared.kernelState.isOperational else { return }
        statusMenuOpenRefresh = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { statusMenuOpenRefresh = nil }
            await updateConfigFiles()
            await MenuItemFactory.refreshExistingMenuItems()
            await ConfigReloadManager.shared.syncConfig()
        }
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        menu.items.forEach {
            ($0.view as? ProxyGroupMenuHighlightDelegate)?.highlight(item: item)
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === statusMenu { statusMenuIsTracking = false }
        menu.items.forEach {
            ($0.view as? ProxyGroupMenuHighlightDelegate)?.highlight(item: nil)
        }
    }
}

// MARK: URL Scheme

extension AppDelegate {
    @objc func handleURL(event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let url = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue else {
            return
        }

        guard let components = URLComponents(string: url),
              let scheme = components.scheme?.lowercased(),
              ["clashmeta", "clashx", "clash"].contains(scheme),
              let host = components.host?.lowercased()
        else { return }

        if host == "install-config" {
            guard let url = components.queryItems?.first(where: { item in
                item.name == "url"
            })?.value else { return }

            let name = components.queryItems?.first(where: { $0.name == "name" })?.value
            Task { @MainActor in
                _ = RemoteConfigViewController.enqueueImport(url: url, name: name)
                self.showPendingSubscriptionImport()
            }
        } else if host == "dashboard", let tab = SidebarItem.fromDashboardLink(components) {
            Task { @MainActor in
                guard ExitManager.shared.quitState == .idle else { return }
                if self.statusMenuInitialized {
                    DashboardManager.shared.showNativePage(tab)
                } else {
                    self.pendingDashboardTab = tab
                }
            }
        } else if host == "update-config" {
            Task {
                await ConfigReloadManager.shared.updateConfig()
            }
        }
    }
}


extension AppDelegate {
    @MainActor
    private func showPendingSubscriptionImport() {
        guard statusMenuInitialized, ExitManager.shared.quitState == .idle,
              let importMenu = remoteConfigAutoupdateMenuItem?.menu, !importMenu.items.isEmpty
        else { return }
        RemoteConfigViewController.presentPendingImportIfNeeded {
            importMenu.performActionForItem(at: 0)
        }
    }

    @MainActor
    private func installConnectionPolicyMenuItem() {
        guard let menu = configSeparatorLine.menu,
              let reloadIndex = menu.items.firstIndex(where: {
                  $0.action == #selector(actionUpdateConfig(_:))
              }),
              !menu.items.contains(where: { $0.action == #selector(toggleKeepConnectionsOnRoutingChanges(_:)) })
        else { return }

        let item = NSMenuItem(
            title: NSLocalizedString("Keep Connections on Proxy or Profile Changes", comment: ""),
            action: #selector(toggleKeepConnectionsOnRoutingChanges(_:)),
            keyEquivalent: "")
        item.toolTip = NSLocalizedString(
            "Existing connections can keep their original route. A core restart can still disconnect them.",
            comment: "")
        item.target = self
        item.state = ConnectionManager.keepConnectionsOnRoutingChanges ? .on : .off
        menu.insertItem(item, at: reloadIndex + 1)
    }

    @objc @MainActor
    private func toggleKeepConnectionsOnRoutingChanges(_ sender: NSMenuItem) {
        ConnectionManager.keepConnectionsOnRoutingChanges.toggle()
        sender.state = ConnectionManager.keepConnectionsOnRoutingChanges ? .on : .off
    }
}
