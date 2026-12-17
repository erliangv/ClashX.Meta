//
//  RemoteConfigViewController.swift
//  ClashX
//
//  Created by yicheng on 2019/7/28.
//  Copyright © 2019 west2online. All rights reserved.
//

import Cocoa

class RemoteConfigViewController: NSViewController {
    @IBOutlet var tableView: NSTableView!
    @IBOutlet var deleteButton: NSButton!
    @IBOutlet var updateButton: NSButton!

    private static let preferredWindowSize = NSSize(width: 430, height: 256)

    private var latestAddedConfig: RemoteConfigModel?

    private struct PendingImport {
        let url: String
        let name: String?
    }

    private static var pendingImports: [PendingImport] = []
    private static weak var visibleImportTarget: RemoteConfigViewController?
    private static var isOpeningImportTarget = false
    private var isEditingSubscription = false
    private var importDeliveryScheduled = false

    // Return false when the caller still needs to show the management window.
    static func enqueueImport(url: String, name: String?) -> Bool {
        pendingImports.append(PendingImport(url: url, name: name))
        guard let target = visibleImportTarget, target.view.window?.isVisible == true else { return false }
        target.schedulePendingImport()
        return true
    }

    static func presentPendingImportIfNeeded(showWindow: () -> Void) {
        guard !pendingImports.isEmpty, !isOpeningImportTarget else { return }
        if let target = visibleImportTarget, target.view.window?.isVisible == true {
            target.schedulePendingImport()
            return
        }
        // Multiple links can arrive while AppKit is still showing the first window.
        isOpeningImportTarget = true
        showWindow()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        preferredContentSize = Self.preferredWindowSize
        configureTableColumns()
        updateButtonStatus()
        tableView.doubleAction = #selector(tableViewDidDoubleClick(tableView:))
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        Self.visibleImportTarget = self
        Self.isOpeningImportTarget = false
        schedulePendingImport()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        if Self.visibleImportTarget === self {
            Self.visibleImportTarget = nil
        }
    }

    private func schedulePendingImport() {
        guard !importDeliveryScheduled, !isEditingSubscription, !Self.pendingImports.isEmpty else { return }
        importDeliveryScheduled = true
        // Let presentation complete before opening the editor's modal loop.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.importDeliveryScheduled = false
            guard Self.visibleImportTarget === self, self.view.window?.isVisible == true,
                  !self.isEditingSubscription, !Self.pendingImports.isEmpty else { return }
            let nextImport = Self.pendingImports.removeFirst()
            self.showAdd(defaultUrl: nextImport.url, name: nextImport.name, allowAlt: true)
        }
    }

    private func configureTableColumns() {
        let updateTimeColumn = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("updateTime"))
        updateTimeColumn?.minWidth = 86
        updateTimeColumn?.width = 86
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        view.window?.level = .floating
        NSApp.activate(ignoringOtherApps: true)
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        RemoteConfigManager.shared.saveConfigs()
    }

    // MARK: Actions

    @IBAction func actionAdd(_ sender: Any) {
        showAdd()
    }

    @IBAction func actionDelete(_ sender: Any) {
        let index = tableView.selectedRow
        if let model = RemoteConfigManager.shared.configs[safe: index], latestAddedConfig === model {
            latestAddedConfig = nil
        }
        RemoteConfigManager.shared.configs.safeRemove(at: index)
        tableView.reloadData()
        updateButtonStatus()
    }

    @IBAction func actionUpdate(_ sender: Any) {
        guard let model = RemoteConfigManager.shared.configs[safe: tableView.selectedRow] else { return }
        requestUpdate(config: model)
        tableView.reloadDataKeepingSelection()
    }
}

extension RemoteConfigViewController {
    func updateButtonStatus() {
        let selectIdx = tableView.selectedRow
        if selectIdx == -1 {
            deleteButton.isEnabled = false
            updateButton.isEnabled = false
            return
        }

        guard let config = RemoteConfigManager.shared.configs[safe: selectIdx] else { return }
        deleteButton.isEnabled = true
        updateButton.isEnabled = !config.updating
    }

    func showAdd(defaultUrl: String? = nil,
                 defaultName: String? = nil,
                 name: String? = nil,
                 allowAlt: Bool = false,
                 ageSecretKey: String? = nil,
                 userAgent: String? = nil) {
        guard !isEditingSubscription else { return }
        isEditingSubscription = true
        defer {
            isEditingSubscription = false
            schedulePendingImport()
        }

        let alertView = NSAlert()
        alertView.addButton(withTitle: NSLocalizedString("OK", comment: ""))
        alertView.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        alertView.messageText = NSLocalizedString("Add a remote config", comment: "")
        let remoteConfigInputView = RemoteConfigAddView.createFromNib()
        if let defaultUrl = defaultUrl {
            remoteConfigInputView.setUrl(string: defaultUrl, name: name, defaultName: defaultName,
                                         ageSecretKey: ageSecretKey, userAgent: userAgent)
        }
        alertView.accessoryView = remoteConfigInputView
        let response = alertView.runModal()

        guard response == .alertFirstButtonReturn else { return }
        guard remoteConfigInputView.isVaild() else {
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("Invalid input", comment: "")
            alert.alertStyle = .warning
            alert.runModal()
            return
        }

        let configName = remoteConfigInputView.getConfigName().0
        let isPlaceHolderName = remoteConfigInputView.getConfigName().1
        let configUrl = remoteConfigInputView.getUrlString()
        let ageSecretKey = remoteConfigInputView.getAgeSecretKey()
        let userAgent = remoteConfigInputView.getUserAgent()
        
        if let existed = RemoteConfigManager.shared.configs.first(where: { $0.name == configName }) {
            guard allowAlt else {
                NSAlert.alert(with: NSLocalizedString("The remote config name is duplicated", comment: ""))
                return
            }
            // An in-progress download owns these fields until it finishes. Otherwise the
            // old response can be decoded or saved with the edited subscription settings.
            guard !existed.updating else {
                NSAlert.alert(with: NSLocalizedString(
                    "This subscription is updating. Wait for it to finish before editing it.",
                    comment: ""
                ))
                return
            }
            existed.url = configUrl
            existed.ageSecretKey = ageSecretKey
            existed.userAgent = userAgent
            latestAddedConfig = existed
            requestUpdate(config: existed)
        } else {
            let remoteConfig = RemoteConfigModel(url: configUrl,
                                                 name: configName,
                                                 updateTime: nil,
                                                 ageSecretKey: ageSecretKey,
                                                 userAgent: userAgent)
            remoteConfig.isPlaceHolderName = !isPlaceHolderName
            RemoteConfigManager.shared.configs.append(remoteConfig)
            requestUpdate(config: remoteConfig)
            latestAddedConfig = remoteConfig
        }

        tableView.reloadData()
        updateButtonStatus()
    }

    func requestUpdate(config: RemoteConfigModel) {
        guard !config.updating else { return }
        config.updating = true
        Task { @MainActor [weak self, weak config] in
            guard let config else { return }
            let errorString = await RemoteConfigManager.updateConfig(config: config)
            config.updating = false
            guard RemoteConfigManager.shared.configs.contains(where: { $0 === config }) else { return }
            if errorString == nil {
                config.updateTime = Date()
                RemoteConfigManager.shared.saveConfigs()
            }

            // Finish the update even if its window closed; only the visible UI owns dialogs or import activation.
            if let self, self.isViewLoaded, self.view.window?.isVisible == true {
                await self.handleVisibleUpdateCompletion(for: config, errorString: errorString)
            } else if errorString == nil, config.name == ConfigManager.selectConfigName {
                await ConfigReloadManager.shared.updateConfig(onlyIfSelected: config.name)
            }
        }
    }

    @MainActor
    private func handleVisibleUpdateCompletion(for config: RemoteConfigModel, errorString: String?) async {
        if let errorString = errorString {
            let alert = NSAlert()
            alert.messageText = errorString
            alert.alertStyle = .warning
            alert.runModal()
        } else {
            if latestAddedConfig === config {
                // Switch to a newly imported profile once, not on every later refresh.
                latestAddedConfig = nil
                await ConfigReloadManager.shared.updateConfig(configName: config.name)
            } else if config.name == ConfigManager.selectConfigName {
                await ConfigReloadManager.shared.updateConfig(onlyIfSelected: config.name)
            }
        }
        tableView.reloadDataKeepingSelection()
    }
}

extension RemoteConfigViewController: NSTableViewDelegate {
    func tableViewSelectionDidChange(_ notification: Notification) {
        updateButtonStatus()
    }

    @objc func tableViewDidDoubleClick(tableView: NSTableView) {
        let row = tableView.clickedRow
        guard let config = RemoteConfigManager.shared.configs[safe: row] else { return }
        if config.isPlaceHolderName {
            showAdd(defaultUrl: config.url,
                    defaultName: config.name,
                    name: nil,
                    allowAlt: true,
                    ageSecretKey: config.ageSecretKey,
                    userAgent: config.userAgent)
        } else {
            showAdd(defaultUrl: config.url,
                    defaultName: nil,
                    name: config.name,
                    allowAlt: true,
                    ageSecretKey: config.ageSecretKey,
                    userAgent: config.userAgent)
        }
    }
}

extension RemoteConfigViewController: NSTableViewDataSource {
    func numberOfRows(in tableView: NSTableView) -> Int {
        return RemoteConfigManager.shared.configs.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let config = RemoteConfigManager.shared.configs[safe: row] else { return nil }

        func setupCell(withIdentifier: String, string: String, textFieldtag: Int = 1) -> NSView? {
            let cell = tableView.makeView(withIdentifier: NSUserInterfaceItemIdentifier(rawValue: withIdentifier), owner: nil)
            if let textField = cell?.viewWithTag(1) as? NSTextField {
                textField.stringValue = string
            } else {
                assertionFailure()
            }

            return cell
        }

        switch tableColumn?.identifier.rawValue ?? "" {
        case "url":
            return setupCell(withIdentifier: "urlCell", string: config.url)
        case "configName":
            return setupCell(withIdentifier: "nameCell", string: config.name)
        case "updateTime":
            return setupCell(withIdentifier: "timeCell", string: config.displayingTimeString())

        default: assertionFailure()
        }
        return nil
    }
}

class RemoteConfigAddView: NSView, NibLoadable {
    @IBOutlet private var urlTextField: NSTextField!
    @IBOutlet private var configNameTextField: NSTextField!
    @IBOutlet var ageSecretTextField: NSTextField!
    @IBOutlet var userAgentTextField: NSTextField!
    
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        // Accessory views in this modal can miss the main Edit menu shortcut.
        // Route ordinary Command-V directly to the active URL field editor only.
        if event.type == .keyDown, event.modifierFlags.intersection(modifiers) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "v",
           let editor = urlTextField?.currentEditor() as? NSTextView,
           window?.firstResponder === editor {
            editor.paste(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    func getUrlString() -> String {
        urlTextField.stringValue
    }
    
    func getAgeSecretKey() -> String? {
        let str = ageSecretTextField.stringValue
        if str.isEmpty || !str.uppercased().starts(with: "AGE-SECRET-KEY") {
            return nil
        }
        return str
    }

    /// Custom User-Agent for downloading this subscription.
    /// Returns nil when empty, so the default UA will be used.
    func getUserAgent() -> String? {
        let str = userAgentTextField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return str.isEmpty ? nil : str
    }

    /// Get the config name
    /// - Returns: return (name, isUserInput)
    func getConfigName() -> (String, Bool) {
        if !configNameTextField.stringValue.isEmpty {
            return (configNameTextField.stringValue, true)
        }
        return (configNameTextField.placeholderString ?? "", false)
    }

    func isVaild() -> Bool {
        return urlTextField.stringValue.isUrlVaild() && !getConfigName().0.isEmpty
    }

    func setUrl(string: String,
                name: String? = nil,
                defaultName: String?,
                ageSecretKey: String? = nil,
                userAgent: String? = nil) {
        urlTextField.stringValue = string

        if let name = name, !name.isEmpty {
            configNameTextField.stringValue = name
        }

        if let defaultName = defaultName, !defaultName.isEmpty {
            configNameTextField.placeholderString = defaultName
        }
        
        if let key = ageSecretKey, !key.isEmpty {
            ageSecretTextField.stringValue = key
        }

        if let ua = userAgent, !ua.isEmpty {
            userAgentTextField.stringValue = ua
        }

        if name == nil && defaultName == nil {
            updateConfigName()
        }
    }

    private func updateConfigName() {
        guard urlTextField.stringValue.isUrlVaild() else { return }
        let urlString = urlTextField.stringValue
        configNameTextField.placeholderString = URL(string: urlString)?.host ?? "unknown"
    }
}

extension RemoteConfigAddView: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        updateConfigName()
    }
}
