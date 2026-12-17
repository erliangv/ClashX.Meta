//
//  SidebarItem.swift
//  ClashX Dashboard
//
//

import Cocoa
import SwiftUI

enum SidebarItem: String, Identifiable, CaseIterable {
    var id: String {
        self.rawValue
    }
    
	case overview = "Overview"
	case proxies = "Proxies"
	case rules = "Rules"
	case conns = "Conns"
	case config = "Config"
	case logs = "Logs"
    
    // A Dashboard deep link only selects one native page. It never takes a URL
    // or arbitrary controller arguments.
    static func fromDashboardLink(_ components: URLComponents) -> SidebarItem? {
        guard components.host?.lowercased() == "dashboard",
              components.user == nil, components.password == nil, components.port == nil,
              components.path.isEmpty || components.path == "/",
              components.fragment == nil,
              let items = components.queryItems, items.count == 1,
              items[0].name == "tab", let tab = items[0].value?.lowercased()
        else { return nil }
        switch tab {
        case "overview": return .overview
        case "proxies": return .proxies
        case "rules": return .rules
        case "connections": return .conns
        case "config": return .config
        case "logs": return .logs
        default: return nil
        }
    }

    var icon: String {
        switch self {
        case .overview:
            "chart.bar.xaxis"
		case .proxies:
			"globe.asia.australia"
		case .rules:
			"waveform.and.magnifyingglass"
        case .conns:
            "app.connected.to.app.below.fill"
        case .config:
            "slider.horizontal.3"
        case .logs:
            "wand.and.stars.inverse"
        }
    }
}
