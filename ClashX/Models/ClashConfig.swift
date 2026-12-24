//
//  ClashConfig.swift
//  ClashX
//
//  Created by CYC on 2018/7/30.
//  Copyright © 2018年 yichengchen. All rights reserved.
//
import CocoaLumberjack
import Foundation
import Network

enum ClashProxyMode: String, Codable {
    case rule
    case global
    case direct
}

extension ClashProxyMode {
    var name: String {
        switch self {
        case .rule: return NSLocalizedString("Rule", comment: "")
        case .global: return NSLocalizedString("Global", comment: "")
        case .direct: return NSLocalizedString("Direct", comment: "")
        }
    }
}

enum ClashLogLevel: String, Codable {
    case info
	case warning
    case error
    case debug
    case silent
    case unknow = "unknown"
}

enum ClashTunStack: String, CaseIterable {
    case system, gvisor, mixed, mips

    var title: String {
        switch self {
        case .system: return "System"
        case .gvisor: return "gVisor"
        case .mixed: return "Mixed"
        case .mips: return "Mips"
        }
    }
}

class ClashConfig: Codable {
	var port: Int
	var socksPort: Int
	var redirPort: Int
	var allowLan: Bool
    var bindAddress: String?
	var mixedPort: Int
	var mode: ClashProxyMode
	var logLevel: ClashLogLevel
	
	var sniffing: Bool
	var ipv6: Bool
	
	var tun: Tun
	var interfaceName: String
	
	struct Tun: Codable {
		let enable: Bool
		let device: String
		let stack: String
		//        let dns-hijack: [String]
		//        let auto-route: Bool
		//        let auto-detect-interface: Bool
	}
	
	var usedHttpPort: Int {
		if mixedPort > 0 {
			return mixedPort
		}
		return port
	}
	
	var usedSocksPort: Int {
		if mixedPort > 0 {
			return mixedPort
		}
		return socksPort
	}
	
    var listenerExcludesLocalIPv4: Bool {
        guard allowLan, let bindAddress,
              let bound = IPv4Address(bindAddress) else { return false }
        // The helper writes 127.0.0.1. An explicit IPv4 bind to another
        // address will not accept that connection; wildcard is different.
        return bound != IPv4Address("0.0.0.0") && bound != IPv4Address("127.0.0.1")
    }

	private enum CodingKeys: String, CodingKey {
		case port, socksPort = "socks-port", redirPort = "redir-port", mixedPort = "mixed-port", allowLan = "allow-lan", bindAddress = "bind-address", mode, logLevel = "log-level", sniffing, tun, interfaceName = "interface-name", ipv6
	}
	
	static func fromData(_ data: Data) -> ClashConfig? {
		let decoder = JSONDecoder()
		do {
			return try decoder.decode(ClashConfig.self, from: data)
		} catch let err {
			Logger.log((err as NSError).description, level: .error)
			return nil
		}
	}
	
	func copy() -> ClashConfig? {
		guard let data = try? JSONEncoder().encode(self) else { return nil }
		let copy = try? JSONDecoder().decode(ClashConfig.self, from: data)
		return copy
	}
}
