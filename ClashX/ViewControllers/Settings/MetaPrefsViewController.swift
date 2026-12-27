//
//  MetaPrefsViewController.swift
//  ClashX Meta
//
//  Copyright © 2023 west2online. All rights reserved.
//

import Cocoa
import Network

class MetaPrefsViewController: NSViewController {
	// Meta Setting
	@IBOutlet var hideUnselectableButton: NSButton!
	
	@IBAction func hideUnselectable(_ sender: NSButton) {
		var newState = NSControl.StateValue.off
		switch sender.state {
		case .off:
			newState = .mixed
		case .mixed:
			newState = .on
		case .on:
			newState = .off
		default:
			return
		}

		sender.state = newState
		MenuItemFactory.hideUnselectable = newState.rawValue
	}
	
    @IBOutlet var overrideSystemDNSButton: NSButton!
    @IBAction func overrideSystemDNSChanged(_ sender: NSButton) {
        ConfigManager.keepSystemDNSWithTun = sender.state != .on
        tunDNSTextField.isEnabled = sender.state == .on
        updateNeedsRestart()
    }

    @IBOutlet var tunDNSTextField: NSTextField!
    @IBAction func tunDNSChanged(_ sender: NSTextField) {
        guard sender.isEnabled else { return }
        let dns = sender.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard dns.isEmpty || IPv4Address(dns) != nil else { return }
        if dns.isEmpty {
            // Keep the previous address and preserve the existing clear-to-opt-out shortcut.
            overrideSystemDNSButton.state = .off
            overrideSystemDNSChanged(overrideSystemDNSButton)
        } else {
            ConfigManager.metaTunDNS = dns
            updateNeedsRestart()
        }
        sender.stringValue = ConfigManager.metaTunDNS
    }

	// Dashboard
	@IBOutlet var useSwiftuiButton: NSButton!
	@IBOutlet var useYacdButton: NSButton!
	@IBOutlet var useXDButton: NSButton!
    @IBOutlet var useZashButton: NSButton!
    
    
    @IBAction func switchDashboard(_ sender: NSButton) {
		switch sender {
		case useSwiftuiButton:
			DashboardManager.shared.useSwiftUI = sender.state == .on
		case useYacdButton:
            DashboardManager.shared.selectWebDashboard(.yacd)
		case useXDButton:
            DashboardManager.shared.selectWebDashboard(.metacubexd)
        case useZashButton:
            DashboardManager.shared.selectWebDashboard(.zashboard)
		default:
			break
		}
		initDashboardButtons()
		updateNeedsRestart()
	}
	
	@IBOutlet var restartTextField: NSTextField!
	
	var prefsSnapshot = [String]()

	override func viewDidLoad() {
        super.viewDidLoad()
		// Meta Setting
		hideUnselectableButton.state = .init(rawValue: MenuItemFactory.hideUnselectable)
		
        overrideSystemDNSButton.state = ConfigManager.keepSystemDNSWithTun ? .off : .on
        tunDNSTextField.isEnabled = overrideSystemDNSButton.state == .on
        tunDNSTextField.placeholderString = ConfigManager.defaultTunDNS
        tunDNSTextField.stringValue = ConfigManager.metaTunDNS
		tunDNSTextField.delegate = self
		
		// Dashboard
		initDashboardButtons()
		
		// Snapshot
		prefsSnapshot = takePrefsSnapshot()
		restartTextField.isHidden = true
    }
	
	func initDashboardButtons() {
		let useSwiftUI = DashboardManager.shared.useSwiftUI
		let dashboard = ConfigManager.webDashboard
		
        useSwiftuiButton.isEnabled = true
		useSwiftuiButton.state = useSwiftUI ? .on : .off
        
        let buttons = [useYacdButton, useXDButton, useZashButton]
        
        buttons.forEach {
            $0?.state = .off
            $0?.isEnabled = !useSwiftUI
        }
        
        switch dashboard {
        case .yacd:
            useYacdButton.state = .on
        case .metacubexd:
            useXDButton.state = .on
        case .zashboard:
            useZashButton.state = .on
        }
	}
	
	func takePrefsSnapshot() -> [String] {
		[
            ConfigManager.metaTunDNS,
            String(ConfigManager.keepSystemDNSWithTun)
		]
	}
	
	func updateNeedsRestart() {
		let needsRestart = prefsSnapshot != takePrefsSnapshot()
		restartTextField.isHidden = !needsRestart
	}
}

extension MetaPrefsViewController: NSTextFieldDelegate {
	func control(_ control: NSControl, textShouldEndEditing fieldEditor: NSText) -> Bool {
        let dns = fieldEditor.string.trimmingCharacters(in: .whitespacesAndNewlines)
        return dns.isEmpty || IPv4Address(dns) != nil
	}
}
