//
//  ClashMetaConfig.swift
//  ClashX Meta

import Foundation
import Cocoa
import Yams

class ClashMetaConfig: NSObject {
	static let initRulePayload = "ClashXMetaInitConfigQWERTYUIOP".lowercased()

    static func bundledDashboardPath() -> String? {
        let subpath: String
        switch ConfigManager.webDashboard {
        case .yacd: subpath = "dashboard/yacd"
        case .metacubexd: subpath = "dashboard/xd"
        case .zashboard: subpath = "dashboard/zashboard"
        }
        guard let htmlURL = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: subpath) else {
            return nil
        }
        return htmlURL.deletingLastPathComponent().path
    }

    struct Config: Codable {
        var externalUI: String?
        var externalUIURL: String?

        init() {
            let bundled = ClashMetaConfig.bundledDashboardPath()
            externalUI = bundled
            // Omitting the URL would activate Mihomo's default dashboard download.
            externalUIURL = bundled == nil ? nil : ""
        }

        var externalController = "127.0.0.1:9090"
        var externalControllerUnix: String?
        var secret: String?

        var port: Int?
        var socksPort: Int?
        var mixedPort: Int?

        var geodataMode: Bool?
		var geoxUrl: [String: String]?

        var logLevel = ConfigOverride.shared.logLevel.rawValue
		
		var rules = ["DOMAIN-KEYWORD,\(initRulePayload),REJECT"]
        
        var safePaths: String?

        var path: String {
            get {
                guard let s = try? YAMLEncoder().encode(self),
                      let path = RemoteConfigManager.createCacheConfig(string: s) else {
                    assertionFailure("Create init config file failed.")
                    return ""
                }
                return path
            }
        }

        enum CodingKeys: String, CodingKey {
            case externalController = "external-controller",
                 externalControllerUnix = "external-controller-unix",
                 externalUI = "external-ui",
                 externalUIURL = "external-ui-url",
                 mixedPort = "mixed-port",
                 port,
                 socksPort = "socks-port",
                 logLevel = "log-level",
                 geodataMode = "geodata-mode",
				 geoxUrl = "geox-url",
                 secret,
				 rules
        }

        mutating func loadDefaultConfigFile(_ path: String) {
            let fm = FileManager.default
            guard let data = fm.contents(atPath: path),
                  let string = String(data: data, encoding: .utf8),
                  let yaml = try? Yams.load(yaml: string) as? [String: Any] else {
                return
            }

            let keys = Config.CodingKeys.self
            if let ec = yaml[keys.externalController.rawValue] as? String {
                externalController = ec
            }

            if let ecUnix = yaml[keys.externalControllerUnix.rawValue] as? String {
                externalControllerUnix = ecUnix
            } else {
                let randomStr = {
                    let chars = "abcdefghijklmnopqrstuvwxyz0123456789"
                    return String((0..<5).map { _ in chars.randomElement()! })
                }()
                externalControllerUnix = "/tmp/clashx_meta_\(randomStr).sock"
            }

            if let s = yaml[keys.secret.rawValue] as? String {
                secret = s
            }

            loadProxyPorts(yaml)

			if let urls = yaml[keys.geoxUrl.rawValue] as? [String: String] {
				geoxUrl = urls
			}
			
			if let mode = yaml[keys.geodataMode.rawValue] as? Bool {
				geodataMode = mode
			}
				
        }

        mutating func loadProxyPorts(_ yaml: [String: Any]) {
            // Zero explicitly disables a listener; it must not hide another configured port.
            port = yaml[CodingKeys.port.rawValue] as? Int
            socksPort = yaml[CodingKeys.socksPort.rawValue] as? Int
            mixedPort = yaml[CodingKeys.mixedPort.rawValue] as? Int
            if port == nil && socksPort == nil && mixedPort == nil {
                mixedPort = 7890
            }
        }

        mutating func applyProxyPortOverride(_ preferred: Int) {
            mixedPort = preferred
            // Separate listeners on other ports are independent of the override.
            if port == preferred { port = 0 }
            if socksPort == preferred { socksPort = 0 }
        }

        mutating func updatePorts(_ usedPorts: Set<Int>, fixedMixedPort: Int?) {
            var availablePorts = Set(1...65535)
            availablePorts.subtract(usedPorts)
            if let fixedMixedPort {
                availablePorts.remove(fixedMixedPort)
            }

            func update(_ port: Int?) -> Int? {
                guard let p = port, p != 0 else { return port }
                guard (1...65535).contains(p) else { return nil }

                if availablePorts.contains(p) {
                    availablePorts.remove(p)
                    return p
                } else if let p = availablePorts.lazy.filter({ $0 >= p }).min() ?? availablePorts.min() {
                    availablePorts.remove(p)
                    return p
                } else {
                    return nil
                }
            }

            port = update(port)
            socksPort = update(socksPort)
            if fixedMixedPort == nil { mixedPort = update(mixedPort) }

            let ecPort: Int = {
                if let port = externalController.components(separatedBy: ":").last,
                   let p = Int(port), (1...65535).contains(p) {
                    return p
                } else {
                    return 9090
                }
            }()

            let preferred = (1...65535).contains(Settings.apiPort) ? Settings.apiPort : ecPort
            externalController = "127.0.0.1:\(update(preferred) ?? 9090)"
        }
    }

    static func generateInitConfig() async -> Config {
        var config = Config()
        let path = await ApiRequest.findConfigPath(configName: ConfigManager.selectConfigName)
		config.loadDefaultConfigFile(path ?? "")
        if Settings.overrideConfigSecret, let custom = Settings.readControllerSecret() {
            config.secret = custom
        }
        if config.secret?.isEmpty != false {
            // Use system-provided random UUID bytes, never a shared default secret.
            config.secret = UUID().uuidString + UUID().uuidString
        }
		ApiRequestTransport.unixSocketPath = config.externalControllerUnix
		return config
    }

    static func updateConfigTun(_ config: Data, enable: Bool) -> String? {
        guard let s = String(data: config, encoding: .utf8),
              var yaml = try? Yams.compose(yaml: s) else {
            return nil
        }

        if yaml["tun"] != nil {
            yaml["tun"]!["enable"] = .init("\(enable)")
        } else {
            yaml["tun"] = [
                "enable": .init("\(enable)"),
                "stack": "system",
                "auto-route": "true",
                "auto-detect-interface": "true",
                "dns-hijack": [
                    "any:53"
                ]
            ]
        }

        guard let ss = try? Yams.serialize(node: yaml),
              let path = RemoteConfigManager.createCacheConfig(string: ss) else {
            return nil
        }
        return path
    }
}
