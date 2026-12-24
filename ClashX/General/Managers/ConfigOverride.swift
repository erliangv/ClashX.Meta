//
//  ConfigOverride.swift
//  ClashX
//

import Darwin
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

    var tunStack: ClashTunStack? {
        get { UserDefaults.standard.string(forKey: "overrideTunStack").flatMap(ClashTunStack.init(rawValue:)) }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue.rawValue, forKey: "overrideTunStack")
            } else {
                UserDefaults.standard.removeObject(forKey: "overrideTunStack")
            }
        }
    }

    @MainActor
    var tunEnable: Bool? {
        let intent = ProxyManager.shared.state.intent
        return intent.tunOverridden ? intent.tunEnabled : nil
    }

    enum ComposeError: LocalizedError {
        case locationUnavailable, missing, permissionDenied, unreadable, invalidEncoding, invalidYAML, cacheUnavailable

        var errorDescription: String? {
            switch self {
            case .locationUnavailable: return NSLocalizedString("The iCloud configuration folder is unavailable.", comment: "")
            case .missing: return NSLocalizedString("The configuration file is missing or has not downloaded yet.", comment: "")
            case .permissionDenied: return NSLocalizedString("ClashX Meta does not have permission to read the configuration file.", comment: "")
            case .unreadable: return NSLocalizedString("The configuration file could not be read.", comment: "")
            case .invalidEncoding: return NSLocalizedString("The configuration file must use UTF-8 encoding.", comment: "")
            case .invalidYAML: return NSLocalizedString("The configuration file does not contain valid YAML.", comment: "")
            case .cacheUnavailable: return NSLocalizedString("The local configuration cache could not be prepared.", comment: "")
            }
        }
    }

    static func configReadError(_ error: Error) -> ComposeError {
        if let cocoaError = error as? CocoaError {
            switch cocoaError.code {
            case .fileNoSuchFile, .fileReadNoSuchFile: return .missing
            case .fileReadNoPermission: return .permissionDenied
            default: break
            }
        }
        let failure = error as NSError
        if failure.domain == NSPOSIXErrorDomain {
            switch failure.code {
            case Int(ENOENT): return .missing
            case Int(EACCES), Int(EPERM): return .permissionDenied
            default: break
            }
        }
        return .unreadable
    }

    /// Probe file access without parsing or loading the whole profile.
    static func checkConfigReadable(at url: URL) throws {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            // Opening a directory may succeed, but it is not a readable profile.
            _ = try handle.read(upToCount: 1)
        } catch {
            throw configReadError(error)
        }
    }

    static func readConfigText(at url: URL) throws -> String {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw configReadError(error)
        }

        guard let text = String(data: data, encoding: .utf8) else {
            throw ComposeError.invalidEncoding
        }
        return text
    }

    struct ComposedConfig {
        let path: String
        let hasTunDNSConflict: Bool
    }

    func composeConfig(configName: String) async throws -> String {
        try await composeConfig(configName: configName, diagnoseTunDNS: false).path
    }

    func composeConfig(configName: String, diagnoseTunDNS: Bool, candidate: [LocalRule]? = nil, layout: RuleLayout? = nil) async throws -> ComposedConfig {
        guard let configPath = await ApiRequest.findConfigPath(configName: configName) else {
            throw ComposeError.locationUnavailable
        }
        let yamlString = try Self.readConfigText(at: URL(fileURLWithPath: configPath))
        guard var yaml = try? Yams.compose(yaml: yamlString) else { throw ComposeError.invalidYAML }
        try Task.checkCancellation()
        Self.normalizeLegacyWebSocketOptions(&yaml)
        await applyOverrides(&yaml)
        let saved = await LocalRule.saved
        let skipped = try LocalRule.merge(candidate ?? saved, profile: configName, into: &yaml, layout: layout ?? .load(configName))
        if skipped > 0 {
            UserNotificationCenter.shared.post(title: "已跳过 \(skipped) 条本地规则", info: "当前配置缺少对应策略组。")
        }
        try Task.checkCancellation()
        guard let result = try? Yams.serialize(node: yaml),
              let path = RemoteConfigManager.createCacheConfig(string: result) else {
            throw ComposeError.cacheUnavailable
        }
        return ComposedConfig(path: path, hasTunDNSConflict: diagnoseTunDNS && Self.hasTunDNSConflict(yaml))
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
        if let ports = Settings.proxyListenerPorts {
            for (key, value) in ports.parameters {
                yaml[key] = .init(String(value))
            }
        } else {
            Self.applyProxyPortOverride(&yaml, preferred: Settings.sessionProxyPort)
        }
        applySnifferOverride(&yaml)
        Self.normalizeLegacyDNSEnable(&yaml)
        Self.applyTunOverride(&yaml, enable: tunEnable, stack: tunStack)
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

    /// Older Clash profiles stored WebSocket options directly on outbound proxies.
    /// Normalize only these nodes, without changing the original subscription or listeners.
    @discardableResult
    static func normalizeLegacyWebSocketOptions(_ yaml: inout Node) -> Bool {
        guard var proxies = yaml["proxies"]?.sequence else { return false }
        var changed = false
        for index in proxies.indices {
            guard var proxy = proxies[index].mapping, proxy["network"]?.string == "ws" else { continue }
            let legacyPath = proxy["ws-path"]
            let legacyHeaders = proxy["ws-headers"]
            guard legacyPath != nil || legacyHeaders != nil else { continue }
            // Do not overwrite malformed canonical options or explicitly supplied fields.
            var options: Node.Mapping
            if let existing = proxy["ws-opts"], existing.null == nil {
                guard let mapping = existing.mapping else { continue }
                options = mapping
            } else {
                options = .init([])
            }
            var migrated = false
            if let path = legacyPath, path.string != nil {
                if options["path"] == nil { options["path"] = path }
                proxy["ws-path"] = nil
                migrated = true
            }
            if let headers = legacyHeaders, headers.mapping != nil {
                if options["headers"] == nil { options["headers"] = headers }
                proxy["ws-headers"] = nil
                migrated = true
            }
            guard migrated else { continue }
            proxy["ws-opts"] = .mapping(options)
            proxies[index] = .mapping(proxy)
            changed = true
        }
        if changed { yaml["proxies"] = .sequence(proxies) }
        return changed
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

    static func applyTunOverride(_ yaml: inout Node, enable: Bool?, stack: ClashTunStack? = nil) {
        let dnsEnabled = yaml["dns"]?["enable"]?.bool == true
        if let tun = yaml["tun"], tun.null == nil {
            guard tun.mapping != nil else { return }
            if let enable {
                yaml["tun"]?["enable"] = .init("\(enable)")
            }
            if let stack {
                yaml["tun"]?["stack"] = .init(stack.rawValue)
            }
            let dnsMode = tun["dns-mode"]?.string
            if !dnsEnabled, tun["dns-hijack"] == nil, dnsMode == nil || dnsMode == "disabled" {
                // Mihomo defaults to hijacking port 53; omitting the field still
                // intercepts requests even when its DNS service is disabled.
                yaml["tun"]?["dns-hijack"] = []
            }
        } else if yaml["tun"] == nil || enable != nil || stack != nil {
            let hijack: Node = dnsEnabled ? ["any:53", "tcp://any:53"] : []
            yaml["tun"] = [
                "enable": .init("\(enable ?? false)"),
                "auto-route": "true",
                "auto-detect-interface": "true",
                "dns-hijack": hijack,
            ]
            if let stack {
                yaml["tun"]?["stack"] = .init(stack.rawValue)
            }
        }
    }

    static func hasTunDNSConflict(_ yaml: Node) -> Bool {
        guard yaml.mapping != nil, yaml["<<"] == nil,
              let tun = yaml["tun"], tun.mapping != nil, tun["<<"] == nil,
              tun["enable"]?.bool == true else { return false }

        if let dns = yaml["dns"], dns.null == nil {
            guard dns.mapping != nil, dns["<<"] == nil else { return false }
            // The kernel's DNS service defaults off; skip unrecognized explicit values.
            if let enabled = dns["enable"], enabled.bool != false { return false }
        }

        return tun["dns-hijack"]?.array().contains { entry in
            guard let endpoint = entry.string else { return false }
            return isUnspecifiedDNSHijack(endpoint)
        } ?? false
    }

    private static func isUnspecifiedDNSHijack(_ endpoint: String) -> Bool {
        let addressPort = endpoint.range(of: "://").map { String(endpoint[$0.upperBound...]) } ?? endpoint
        guard let colon = addressPort.lastIndex(of: ":") else { return false }
        let port = addressPort[addressPort.index(after: colon)...]
        guard !port.isEmpty, port.utf8.allSatisfy({ (48...57).contains($0) }),
              UInt16(port) != nil else { return false }

        let host = addressPort[..<colon]
        if host == "any" || host == "0.0.0.0" { return true }
        guard host.first == "[", host.last == "]" else { return false }
        let ipv6Address = String(host.dropFirst().dropLast())
        guard !ipv6Address.utf8.contains(0) else { return false }
        var ipv6 = in6_addr()
        // Mihomo checks IsUnspecified independently of the configured port and
        // sends every port-53 packet that enters TUN to its internal DNS service.
        return inet_pton(AF_INET6, ipv6Address, &ipv6) == 1 &&
            withUnsafeBytes(of: &ipv6) { $0.allSatisfy { $0 == 0 } }
    }

    private func readFileString(_ path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
