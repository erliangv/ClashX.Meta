//
//  DashboardManagerSwiftUI.swift
//  ClashX Meta
//
//  Copyright © 2023 west2online. All rights reserved.
//

import Cocoa
import RxSwift


class DashboardManager: NSObject {
	
	static let shared = DashboardManager()

	let appNameResolver = AppNameResolver()

	override init() {
	}
	
    var useSwiftUI: Bool {
        get { ConfigManager.useSwiftUIDashboard }
        set {
            guard newValue != useSwiftUI else { return }
            let wasOpen = dashboardWindowController?.window?.isVisible == true
                || clashWebWindowController?.window?.isVisible == true
            ConfigManager.useSwiftUIDashboard = newValue
            if newValue {
                clashWebWindowController?.close()
            } else {
                dashboardWindowController?.close()
            }
            if wasOpen { show(nil) }
        }
    }

    func selectWebDashboard(_ dashboard: WebDashboard) {
        guard dashboard != ConfigManager.webDashboard else { return }
        ConfigManager.webDashboard = dashboard
        // Update an open web dashboard without stopping the proxy, activating
        // its window, or opening a new one while the user is in Settings.
        if let controller = clashWebWindowController?.contentViewController as? ClashWebViewContoller {
            controller.loadWebRecourses()
        }
    }

	var dashboardWindowController: DashboardWindowController?
	
	var clashWebWindowController: ClashWebViewWindowController?

	func show(_ sender: NSMenuItem?) {
		if useSwiftUI {
			clashWebWindowController = nil
			showSwiftUIWindow(sender)
		} else {
			dashboardWindowController = nil
			showWebWindow(sender)
		}
	}
	
	func showWebWindow(_ sender: NSMenuItem?) {
		if clashWebWindowController == nil {
			clashWebWindowController = ClashWebViewWindowController.create()
			clashWebWindowController?.onWindowClose = {
				[weak self] in
				self?.clashWebWindowController = nil
			}
		}
		clashWebWindowController?.showWindow(sender)
	}
	
}

extension DashboardManager {
    @MainActor
    func showNativePage(_ tab: SidebarItem) {
        showSwiftUIWindow(nil)
        if let nativeDashboard = dashboardWindowController?.window?.contentViewController as? DashboardSplitViewController {
            nativeDashboard.dashboardModel.chromeState.selection = tab
            if tab == .config { nativeDashboard.dashboardModel.chromeState.configContentSegment = .profiles }
        }
    }

	func showSwiftUIWindow(_ sender: NSMenuItem?) {
		if dashboardWindowController == nil {
			dashboardWindowController = DashboardWindowController.create()
			dashboardWindowController?.onWindowClose = {
				[weak self] in
				self?.dashboardWindowController = nil
			}
		}
		
		dashboardWindowController?.set(ConfigManager.apiUrl, secret: ConfigManager.shared.overrideSecret ?? ConfigManager.shared.apiSecret)
		
		dashboardWindowController?.showWindow(sender)
	}
	
}
