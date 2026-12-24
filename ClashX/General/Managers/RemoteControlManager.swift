//
//  RemoteControlManager.swift
//  ClashX Pro
//
//  Created by 称一称 on 2020/6/16.
//  Copyright © 2020 west2online. All rights reserved.
//

import Cocoa

class RemoteControl: Codable {
    let name: String
    let url: String
    let secret: String
    let uuid: String

    init(name: String, url: String, secret: String) {
        self.name = name
        self.url = url
        self.secret = secret
        uuid = UUID().uuidString
    }
}

class RemoteControlManager {
    enum Recorder {
        @UserDefault("selectedRemoteControlConfigID", defaultValue: "")
        static var selected: String
    }

    static let shared = RemoteControlManager()
    static var configs: [RemoteControl] = loadConfig() {
        didSet {
            if let encoded = try? JSONEncoder().encode(configs) {
                UserDefaults.standard.set(encoded, forKey: "kRemoteControls")
            }
            NotificationCenter.default.post(name: .dashboardControllersChanged, object: nil)
        }
    }

    static var selectConfig: RemoteControl? {
        didSet {
            Recorder.selected = selectConfig?.uuid ?? ""
        }
    }

    static func loadConfig() -> [RemoteControl] {
        if let savedConfigs = UserDefaults.standard.object(forKey: "kRemoteControls") as? Data {
            if let loadedConfig = try? JSONDecoder().decode([RemoteControl].self, from: savedConfigs) {
                return loadedConfig
            } else {
                assertionFailure()
                return []
            }
        }
        return []
    }

    @MainActor
    static func setup() async {
        updateDropDownMenuItems()
        try? await Task.sleep(seconds: 0.5)
        if let config = configs.first(where: { $0.uuid == Recorder.selected }) {
            select(config)
        } else {
            Recorder.selected = ""
        }
    }

    @MainActor
    static func select(_ config: RemoteControl?) {
        selectConfig = config
        updateRemoteControl()
        NotificationCenter.default.post(name: .dashboardControllersChanged, object: nil)
    }

    static func updateRemoteControl() {
        if let config = selectConfig, let url = URL(string: config.url) {
            ConfigManager.shared.overrideApiURL = url
            ConfigManager.shared.overrideSecret = config.secret
        } else {
            selectConfig = nil
            ConfigManager.shared.overrideApiURL = nil
            ConfigManager.shared.overrideSecret = nil
        }
        ClashProxy.cleanCache()
        Task { @MainActor in
            ConfigReloadManager.shared.resetStreamApi()
            await ConfigReloadManager.shared.syncConfig()
            await MenuItemFactory.recreateProxyMenuItems()
        }
        updateDropDownMenuItems()
    }

    static func updateDropDownMenuItems() {
        let d = AppDelegate.shared
        let enable = selectConfig == nil
        d.statusMenu.autoenablesItems = enable
        [d.copyExportCommandMenuItem, d.copyExportCommandExternalMenuItem, d.proxySettingMenuItem, d.tunModeMenuItem].forEach {
            $0?.isEnabled = enable
        }
    }
}
