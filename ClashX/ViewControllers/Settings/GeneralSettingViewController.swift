//
//  GeneralSettingViewController.swift
//  ClashX Pro
//
//  Created by yicheng on 2022/11/20.
//  Copyright © 2022 west2online. All rights reserved.
//

import Cocoa
import RxSwift

class GeneralSettingViewController: NSViewController {
    @IBOutlet var ignoreListTextView: NSTextView!
    @IBOutlet var launchAtLoginButton: NSButton!

    @IBOutlet var reduceNotificationsButton: NSButton!
    @IBOutlet var useiCloudButton: NSButton!

    @IBOutlet var allowApiLanUsageSwitcher: NSButton!
    @IBOutlet var proxyPortTextField: NSTextField!
    @IBOutlet var apiPortTextField: NSTextField!
    @IBOutlet var ssidSuspendTextField: NSTextView!

    @IBOutlet var apiSecretTextField: NSTextField!

    @IBOutlet var apiSecretOverrideButton: NSButton!

    @IBOutlet var ipv6Button: NSButton!
    @IBOutlet var speedTestUrlField: NSTextField!

    var disposeBag = DisposeBag()
    override func viewDidLoad() {
        super.viewDidLoad()
        speedTestUrlField.stringValue = Settings.benchMarkUrl
        speedTestUrlField.placeholderString = Settings.defaultBenchmarkUrl
        ignoreListTextView.string = Settings.proxyIgnoreList.joined(separator: ",")
        ignoreListTextView.rx
            .string.debounce(.milliseconds(500), scheduler: MainScheduler.instance)
            .map { $0.components(separatedBy: ",").filter { !$0.isEmpty } }
            .subscribe { arr in
                Settings.proxyIgnoreList = arr
            }.disposed(by: disposeBag)

        ssidSuspendTextField.string = Settings.disableSSIDList.joined(separator: ",")
        ssidSuspendTextField.rx
            .string.debounce(.milliseconds(500), scheduler: MainScheduler.instance)
            .map { $0.components(separatedBy: ",").filter { !$0.isEmpty } }
            .subscribe { arr in
                Settings.disableSSIDList = arr
                Task { @MainActor in
                    await SSIDSuspendTool.shared.update()
                }
            }.disposed(by: disposeBag)

        LaunchAtLogin.shared.isLaunchAtLoginEnabledRelay
            .map { $0 ? .on : .off }
            .bind(to: launchAtLoginButton.rx.state)
            .disposed(by: disposeBag)
        // Opening Settings must not register or unregister the app.
        launchAtLoginButton.rx.state.skip(1).map { $0 == .on }.subscribe {
            LaunchAtLogin.shared.isEnabled = $0
        }.disposed(by: disposeBag)

        ICloudManager.shared.useICloudRelay
            .map { $0 ? .on : .off }
            .bind(to: useiCloudButton.rx.state)
            .disposed(by: disposeBag)
        useiCloudButton.rx.state.map { $0 == .on }.subscribe {
            ICloudManager.shared.userEnableiCloud = $0
        }.disposed(by: disposeBag)
        reduceNotificationsButton.toolTip = NSLocalizedString("Reduce alerts if notification permission is disabled", comment: "")
        reduceNotificationsButton.state = Settings.disableNoti ? .on : .off
        reduceNotificationsButton.rx.state.map { $0 == .on }.subscribe {
            Settings.disableNoti = $0
        }.disposed(by: disposeBag)

        ipv6Button.state = Settings.enableIPV6 ? .on : .off
        ipv6Button.rx.state.map { $0 == .on }.subscribe {
            Settings.enableIPV6 = $0
        }.disposed(by: disposeBag)

        proxyPortTextField.integerValue = ConfigManager.shared.lastLocalConfig?.mixedPort ??
            Settings.proxyListenerPorts?.mixed ?? Settings.proxyPort
        proxyPortTextField.toolTip = NSLocalizedString(
            "Press Return to apply the mixed proxy port. Zero disables the listener.",
            comment: ""
        )
        proxyPortTextField.target = self
        proxyPortTextField.action = #selector(saveProxyPort)
        apiPortTextField.integerValue = Settings.apiPort
        apiPortTextField.toolTip = NSLocalizedString(
            "Use 0 to follow the profile port. Changes take effect after restarting ClashX Meta.", comment: ""
        )
        apiSecretTextField.toolTip = NSLocalizedString(
            "Leave blank to keep the saved secret. Changes take effect after restarting ClashX Meta.", comment: ""
        )
        // A stored secret is never read back into the settings UI.
        apiSecretOverrideButton.state = Settings.overrideConfigSecret ? .on : .off
        apiSecretOverrideButton.target = self
        apiSecretOverrideButton.action = #selector(saveControllerSecret)
        apiSecretTextField.target = self
        apiSecretTextField.action = #selector(saveControllerSecret)
        apiPortTextField.target = self
        apiPortTextField.action = #selector(saveControllerPort)

        allowApiLanUsageSwitcher.state = .off
        allowApiLanUsageSwitcher.isEnabled = false
    }

    @objc private func saveProxyPort() {
        guard proxyPortTextField.isEnabled else { return }
        guard RemoteControlManager.selectConfig == nil,
              let config = ConfigManager.shared.currentConfig,
              let mixed = Settings.parseProxyPort(proxyPortTextField.stringValue) else {
            proxyPortTextField.integerValue = ConfigManager.shared.lastLocalConfig?.mixedPort ??
                Settings.proxyListenerPorts?.mixed ?? Settings.proxyPort
            return
        }
        guard mixed != config.mixedPort else { return }
        let ports = ProxyListenerPorts(http: config.port, socks5: config.socksPort,
                                       mixed: mixed, redir: config.redirPort)
        proxyPortTextField.isEnabled = false
        Task { @MainActor [weak self] in
            let error = await ConfigReloadManager.shared.setProxyListenerPorts(ports)
            guard let self else { return }
            self.proxyPortTextField.isEnabled = true
            self.proxyPortTextField.integerValue = ConfigManager.shared.lastLocalConfig?.mixedPort ?? config.mixedPort
            if let error {
                UserNotificationCenter.shared.post(
                    title: NSLocalizedString("Could not apply proxy ports", comment: ""),
                    info: error,
                    notiOnly: false
                )
            }
        }
    }

    @objc private func saveControllerPort() {
        guard let port = Int(apiPortTextField.stringValue), (0...65535).contains(port) else {
            apiPortTextField.integerValue = Settings.apiPort
            return
        }
        Settings.apiPort = port
    }

    @objc private func saveControllerSecret(_ sender: NSControl) {
        if sender === apiSecretOverrideButton, apiSecretOverrideButton.state == .off {
            Settings.overrideConfigSecret = false
            return
        }
        let secret = apiSecretTextField.stringValue
        if secret.isEmpty && sender === apiSecretTextField { return }
        if !secret.isEmpty {
            guard Settings.saveControllerSecret(secret) else {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = NSLocalizedString("Could not save the API secret. Use 1–256 visible ASCII characters without spaces and check Keychain access.", comment: "")
                alert.runModal()
                apiSecretOverrideButton.state = Settings.overrideConfigSecret ? .on : .off
                return
            }
            apiSecretTextField.stringValue = ""
        } else if !Settings.overrideConfigSecret && Settings.readControllerSecret() == nil {
            apiSecretOverrideButton.state = .off
            return
        }
        apiSecretOverrideButton.state = .on
        Settings.overrideConfigSecret = true
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(nil)
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        let url = speedTestUrlField.stringValue
        if url.isUrlVaild() || url.isEmpty {
            Settings.benchMarkUrl = url
        }
        Task { @MainActor in
            SSIDSuspendTool.shared.showNoticeOnNotPermission = true
            await SSIDSuspendTool.shared.requestPermissionIfNeed()
            await SSIDSuspendTool.shared.update()
        }
    }

    @IBAction func actionResetIgnoreList(_ sender: Any) {
        ignoreListTextView.string = Settings.proxyIgnoreListDefaultValue.joined(separator: ",")
        Settings.proxyIgnoreList = Settings.proxyIgnoreListDefaultValue
    }
}
