//
//  ConfigOverride.swift
//  ClashX
//

import Foundation
import Yams

final class ConfigOverride {
    static let shared = ConfigOverride()

    private init() {}

    // MARK: - Always Override

    var logLevel: ClashLogLevel {
        get { ClashLogLevel(rawValue: UserDefaults.standard.string(forKey: "selectLoggingApiLevel") ?? "") ?? .info }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "selectLoggingApiLevel") }
    }

    // MARK: - Optional Override

    var allowLan: Bool? {
        get { UserDefaults.standard.object(forKey: "allowConnectFromLan") as? Bool }
        set {
            if let v = newValue {
                UserDefaults.standard.set(v, forKey: "allowConnectFromLan")
            } else {
                UserDefaults.standard.removeObject(forKey: "allowConnectFromLan")
            }
        }
    }

    var mode: ClashProxyMode {
        get { ClashProxyMode(rawValue: UserDefaults.standard.string(forKey: "selectOutBoundMode") ?? "") ?? .rule }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "selectOutBoundMode") }
    }

    // MARK: - Forced Default Override

    var snifferEnable: Bool? {
        get { UserDefaults.standard.object(forKey: "overrideSnifferEnable") as? Bool }
        set {
            if let v = newValue {
                UserDefaults.standard.set(v, forKey: "overrideSnifferEnable")
            } else {
                UserDefaults.standard.removeObject(forKey: "overrideSnifferEnable")
            }
        }
    }

    @MainActor
    var tunEnable: Bool? {
        let intent = ProxyManager.shared.state.intent
        return intent.tunOverridden ? intent.tunEnabled : nil
    }

    func composeConfig(configName: String) async -> String? {
        guard let configPath = await ApiRequest.findConfigPath(configName: configName),
              let yamlString = readFileString(configPath),
              var yaml = try? Yams.compose(yaml: yamlString) else {
            return nil
        }

        await applyOverrides(&yaml)

        guard let result = try? Yams.serialize(node: yaml),
              let path = RemoteConfigManager.createCacheConfig(string: result) else {
            return nil
        }
        return path
    }

    @MainActor
    func applyOverrides(_ yaml: inout Node) {
        if let allowLan = allowLan {
            yaml["allow-lan"] = .init("\(allowLan)")
        }
        yaml["mode"] = .init(mode.rawValue)
        yaml["log-level"] = .init(logLevel.rawValue)

        Self.applyBundledDashboardPolicy(
            &yaml,
            isLocalBundledDashboard: RemoteControlManager.selectConfig == nil &&
                ClashMetaConfig.bundledDashboardPath() != nil
        )
        Self.applyProxyPortOverride(&yaml, preferred: Settings.sessionProxyPort)
        applySnifferOverride(&yaml)
        Self.normalizeLegacyDNSEnable(&yaml)
        Self.applyTunOverride(&yaml, enable: tunEnable)
    }

    static func applyBundledDashboardPolicy(_ yaml: inout Node, isLocalBundledDashboard: Bool) {
        guard isLocalBundledDashboard else { return }
        for key in ["external-ui", "external-ui-url"] {
            if let node = yaml[key], node.null == nil,
               let value = node.string, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // An explicitly configured dashboard belongs to the profile.
                return
            }
        }
        // Profile reload resets the updater, but the static HTTP route still
        // serves the bundled files. Prevent a "successful" update elsewhere.
        yaml["external-ui-url"] = .init("", .implicit, .doubleQuoted)
    }

    static func applyProxyPortOverride(_ yaml: inout Node, preferred: Int?) {
        guard let preferred else { return }
        yaml["mixed-port"] = .init(String(preferred))
        for key in ["port", "socks-port"] where yaml[key]?.int == preferred {
            yaml[key] = .init("0")
        }
    }

    private func applySnifferOverride(_ yaml: inout Node) {
        if yaml["sniffer"] != nil {
            if let snifferEnable = snifferEnable {
                yaml["sniffer"]!["enable"] = .init("\(snifferEnable)")
            }
        } else {
            yaml["sniffer"] = [
                "enable": .init("\(snifferEnable ?? false)"),
                "sniff": [
                    "HTTP": [
                        "ports": ["80", "8080-8880"],
                        "override-destination": "true",
                    ],
                    "TLS": [
                        "ports": ["443", "8443"],
                    ],
                    "QUIC": [
                        "ports": ["443", "8443"],
                    ],
                ],
                "skip-domain": [
                    "Mijia Cloud",
                    "+.push.apple.com",
                ],
            ]
        }
    }

    static func normalizeLegacyDNSEnable(_ yaml: inout Node) {
        // Some legacy profiles used "enabled"; Mihomo recognizes "enable".
        // Only recover an explicit boolean and never overwrite a canonical setting.
        guard var dns = yaml["dns"]?.mapping, dns["enable"] == nil,
              let legacy = dns["enabled"]?.bool else { return }
        dns["enable"] = .init(String(legacy))
        dns["enabled"] = nil
        yaml["dns"] = .mapping(dns)
    }

    static func applyTunOverride(_ yaml: inout Node, enable: Bool?) {
        let dnsEnabled = yaml["dns"]?["enable"]?.bool == true
        if let tun = yaml["tun"], tun.null == nil {
            guard tun.mapping != nil else { return }
            if let enable {
                yaml["tun"]?["enable"] = .init("\(enable)")
            }
            let dnsMode = tun["dns-mode"]?.string
            if !dnsEnabled, tun["dns-hijack"] == nil, dnsMode == nil || dnsMode == "disabled" {
                // Mihomo defaults to hijacking port 53; omitting the field still
                // intercepts requests even when its DNS service is disabled.
                yaml["tun"]?["dns-hijack"] = []
            }
        } else if yaml["tun"] == nil || enable != nil {
            let hijack: Node = dnsEnabled ? ["any:53", "tcp://any:53"] : []
            yaml["tun"] = [
                "enable": .init("\(enable ?? false)"),
                "auto-route": "true",
                "auto-detect-interface": "true",
                "dns-hijack": hijack,
            ]
        }
    }

    private func readFileString(_ path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
