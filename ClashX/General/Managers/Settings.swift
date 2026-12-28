//
//  Settings.swift
//  ClashX
//
//  Created by yicheng on 2020/12/18.
//  Copyright © 2020 west2online. All rights reserved.
//

import Foundation
import Security
struct ProxyListenerPorts: Codable, Equatable {
    let http: Int
    let socks5: Int
    let mixed: Int
    let redir: Int

    init(http: Int, socks5: Int, mixed: Int, redir: Int) {
        self.http = http
        self.socks5 = socks5
        self.mixed = mixed
        self.redir = redir
    }

    init(_ config: ClashConfig) {
        self.init(http: config.port, socks5: config.socksPort, mixed: config.mixedPort, redir: config.redirPort)
    }

    var parameters: [String: Int] {
        ["port": http, "socks-port": socks5, "mixed-port": mixed, "redir-port": redir]
    }

    var enabledPorts: Set<Int> { Set(parameters.values.filter { $0 != 0 }) }

    var isValid: Bool {
        let values = parameters.values
        return values.allSatisfy { (0...65535).contains($0) } &&
            enabledPorts.count == values.filter { $0 != 0 }.count
    }

    /// Mihomo can return 204 for an unsuccessful listener bind. Move listeners
    /// whose current address another listener needs out of the way first.
    func releasesNeeded(by destination: Self) -> [String: Int] {
        let requested = destination.parameters
        return parameters.reduce(into: [:]) { staged, entry in
            guard entry.value != 0,
                  requested.contains(where: { $0.key != entry.key && $0.value == entry.value })
            else { return }
            staged[entry.key] = 0
        }
    }
}

enum Settings {
    static let defaultMmdbDownloadUrl = "https://github.com/Dreamacro/maxmind-geoip/releases/latest/download/Country.mmdb"
    @UserDefault("mmdbDownloadUrl", defaultValue: defaultMmdbDownloadUrl)
    static var mmdbDownloadUrl: String

    @UserDefault("filterInterface", defaultValue: true)
    static var filterInterface: Bool

    @UserDefault("disableNoti", defaultValue: false)
    static var disableNoti: Bool

    @UserDefault("configAutoUpdateInterval", defaultValue: 48 * 60 * 60)
    static var configAutoUpdateInterval: TimeInterval

    static let proxyIgnoreListDefaultValue = ["192.168.0.0/16",
                                              "10.0.0.0/8",
                                              "172.16.0.0/12",
                                              "127.0.0.1",
                                              "localhost",
                                              "*.local",
                                              "timestamp.apple.com",
                                              "sequoia.apple.com",
                                              "seed-sequoia.siri.apple.com"]
    @UserDefault("proxyIgnoreList", defaultValue: proxyIgnoreListDefaultValue)
    static var proxyIgnoreList: [String]

    @UserDefault("disableMenubarNotice", defaultValue: false)
    static var disableMenubarNotice: Bool

    // The old disabled field could write its displayed port through a binding.
    // Only a port explicitly saved with the new field may override a profile.
    @UserDefault("proxyMixedPortOverride", defaultValue: 0)
    static var proxyPort: Int


    /// A complete listener edit is a deliberate local override, including
    /// explicit zeroes. Keep the legacy mixed-only preference for migration.
    static var proxyListenerPorts: ProxyListenerPorts? {
        get {
            guard let data = UserDefaults.standard.data(forKey: "proxyListenerPortOverrides"),
                  let ports = try? JSONDecoder().decode(ProxyListenerPorts.self, from: data),
                  ports.isValid else { return nil }
            return ports
        }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: "proxyListenerPortOverrides")
            } else {
                UserDefaults.standard.removeObject(forKey: "proxyListenerPortOverrides")
            }
        }
    }

    static func parseProxyPort(_ text: String) -> Int? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return 0 }
        guard let port = Int(value), (0...65535).contains(port) else { return nil }
        return port
    }

    // Keep the chosen port stable across config reloads until the next launch.
    static let sessionProxyPort: Int? = {
        let saved = proxyPort
        return (1...65535).contains(saved) ? saved : nil
    }()

    @UserDefault("apiPort", defaultValue: 0)
    static var apiPort: Int

    @UserDefault("apiPortAllowLan", defaultValue: false)
    static var apiPortAllowLan: Bool

    static let autoNetworkRecoveryKey = "autoNetworkRecovery"
    @UserDefault(autoNetworkRecoveryKey, defaultValue: true)
    static var autoNetworkRecovery: Bool

    @UserDefault("disableSSIDList", defaultValue: [])
    static var disableSSIDList: [String]

    @UserDefault("enableIPV6", defaultValue: false)
    static var enableIPV6: Bool

    private static var controllerSecretQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "ClashX.Meta") + ".controller",
         kSecAttrAccount as String: "local-api-secret"]
    }

    static func validControllerSecret(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    static func readControllerSecret() -> String? {
        var query = controllerSecretQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8),
              validControllerSecret(value) else { return nil }
        return value
    }

    @discardableResult
    static func saveControllerSecret(_ value: String) -> Bool {
        guard validControllerSecret(value) else { return false }
        let attrs = [kSecValueData as String: Data(value.utf8)]
        let result = SecItemUpdate(controllerSecretQuery as CFDictionary, attrs as CFDictionary)
        if result == errSecSuccess { return true }
        guard result == errSecItemNotFound else { return false }
        return SecItemAdd(controllerSecretQuery.merging(attrs) { _, new in new } as CFDictionary, nil) == errSecSuccess
    }

    @UserDefault("overrideConfigSecret", defaultValue: false)
    static var overrideConfigSecret: Bool

    @UserDefault("kBuiltInApiMode", defaultValue: true)
    static var builtInApiMode: Bool

    @UserDefault("hideStatusBarIconWithSpeed", defaultValue: false)
    static var hideStatusBarIconWithSpeed: Bool

    static let disableShowCurrentProxyInMenu = !AppDelegate.isAboveMacOS14

    static let defaultBenchmarkUrl = "http://cp.cloudflare.com/generate_204"
    @UserDefault("benchMarkUrl", defaultValue: defaultBenchmarkUrl)
    static var benchMarkUrl: String {
        didSet {
            if benchMarkUrl.isEmpty {
                benchMarkUrl = defaultBenchmarkUrl
            }
        }
    }

    @UserDefault("kDisableRestoreProxy", defaultValue: false)
    static var disableRestoreProxy: Bool
}
