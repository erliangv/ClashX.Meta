//
//  DashboardToolbarController.swift
//  ClashX Meta
//
//  AppKit-owned NSToolbar bridged to the SwiftUI dashboard through shared
//  ObservableObject state. Layout is fully deterministic across macOS 13+.
//  Structural patterns revived from the legacy pre-SwiftUI dashboard.
//

import Cocoa
import Combine
import UniformTypeIdentifiers

extension NSToolbarItem.Identifier {
	static let dashSegmentedProxies = NSToolbarItem.Identifier("DashSegmentedProxies")
	static let dashSegmentedRules = NSToolbarItem.Identifier("DashSegmentedRules")
	static let dashSegmentedConns = NSToolbarItem.Identifier("DashSegmentedConns")
	static let dashSegmentedConfig = NSToolbarItem.Identifier("DashSegmentedConfig")
	static let dashUpdateAllProxies = NSToolbarItem.Identifier("DashUpdateAllProxies")
	static let dashUpdateAllRules = NSToolbarItem.Identifier("DashUpdateAllRules")
	static let dashAddRule = NSToolbarItem.Identifier("DashAddRule")
	static let dashMode = NSToolbarItem.Identifier("DashMode")
	static let dashUndoRules = NSToolbarItem.Identifier("DashUndoRules")
	static let dashApplyRules = NSToolbarItem.Identifier("DashApplyRules")
	static let dashHideNames = NSToolbarItem.Identifier("DashHideNames")
	static let dashSearch = NSToolbarItem.Identifier("DashSearch")
	static let dashPauseRefresh = NSToolbarItem.Identifier("DashPauseRefresh")
	static let dashCloseFilteredConns = NSToolbarItem.Identifier("DashCloseFilteredConns")
	static let dashStopAll = NSToolbarItem.Identifier("DashStopAll")
	static let dashSourceIP = NSToolbarItem.Identifier("DashSourceIP")
	static let dashLogFilter = NSToolbarItem.Identifier("DashLogFilter")
	static let dashLogLevel = NSToolbarItem.Identifier("DashLogLevel")
}

@MainActor
final class DashboardToolbarController: NSObject, NSMenuDelegate {
	private enum ToolbarUpdateStrategy {
		case full
		case diff
	}

	private let chromeState: DashboardChromeState
	private let toolbarState: DashboardToolbarState
	private let connsStorage: ClashConnsStorage

	private(set) var toolbar: NSToolbar!
	private weak var attachedWindow: NSWindow?

	private var cancellables = Set<AnyCancellable>()
	private var trampolines = [ActionTrampoline]()
	private var itemCache = [NSToolbarItem.Identifier: NSToolbarItem]()
	private var lastSourceIPs: [String] = []
	private var lastAppNames: [String] = []
	private var lastHasInternal = false
	private var isClosingFilteredConnections = false
	private let modes: [ClashProxyMode] = [.direct, .rule, .global]
	private var switching = false
	// Guards per-tick setLabel calls; conns streams publish far more often than counts change.
	private var lastSegmentCounts = (active: -1, closed: -1)
	private let logLevels: [ClashLogLevel] = [.silent, .error, .warning, .info, .debug]

	// Precomputed app name / path maps — rebuilt when conns change.
	private var cachedAppNames: [String: String] = [:]   // processPath → appName
	private var cachedAppToPath: [String: (String, String)] = [:]  // appName → (processPath, process)
	private var cachedIcons: [String: NSImage] = [:]     // appName → icon

	// MARK: - Init / Attach

	init(chromeState: DashboardChromeState,
	     toolbarState: DashboardToolbarState,
	     connsStorage: ClashConnsStorage) {
		self.chromeState = chromeState
		self.toolbarState = toolbarState
		self.connsStorage = connsStorage
		super.init()

		let tb = NSToolbar(identifier: "DashboardToolbar")
		tb.delegate = self
		tb.displayMode = .iconOnly
		toolbar = tb

		subscribe()
	}

	func attach(to window: NSWindow) {
		attachedWindow = window
		window.toolbar = toolbar
		updateToolbar(.full)
		if cachedControl(.dashSourceIP) != nil {
			repopulateGroupedFilterMenu()
		}
		updatePopupSelection()
		Task { await updateFilteredSegmentLabels() }
	}

	// MARK: - Desired layout

	/// True when there is connection data to filter by (drives `.dashSourceIP`).
	private var hasConnsData: Bool {
		!connsStorage.allSourceIPs.isEmpty || !connsStorage.conns.isEmpty || !connsStorage.closedConns.isEmpty
	}

	private var hasConnectionSearch: Bool {
		!toolbarState.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
	}

	private func desiredIdentifiers() -> [NSToolbarItem.Identifier] {
		var ids: [NSToolbarItem.Identifier] = [.toggleSidebar, .sidebarTrackingSeparator]
		switch chromeState.selection {
		case .config:
			ids.append(contentsOf: [.dashSegmentedConfig, .flexibleSpace])
			if chromeState.configContentSegment == .core { ids.append(.dashMode) }
		case .proxies:
			ids.append(contentsOf: [.dashSegmentedProxies, .flexibleSpace])
			if chromeState.proxyContentSegment == .proxyProviders { ids.append(.dashUpdateAllProxies) }
			ids.append(.dashHideNames)
		case .rules:
			ids.append(contentsOf: [.dashSegmentedRules, .flexibleSpace])
			if chromeState.ruleContentSegment == .ruleProviders {
				ids.append(.dashUpdateAllRules)
			} else {
				if toolbarState.pendingRules { ids.append(contentsOf: [.dashUndoRules, .dashApplyRules]) }
				ids.append(.dashAddRule)
			}
		case .conns:
			ids.append(contentsOf: [.dashSegmentedConns, .flexibleSpace, .dashPauseRefresh])
			if hasConnectionSearch, !toolbarState.connShowClosed {
				ids.append(.dashCloseFilteredConns)
			}
			ids.append(.dashStopAll)
			if hasConnsData { ids.append(.dashSourceIP) }
		case .logs:
			ids.append(contentsOf: [.dashLogFilter, .dashLogLevel])
		default:
			break
		}
		if needsSearch { ids.append(.dashSearch) }
		return ids
	}

	private var needsSearch: Bool {
		switch chromeState.selection {
		case .proxies, .rules, .conns, .logs:
			return true
		default:
			return false
		}
	}

	private func updateToolbar(_ strategy: ToolbarUpdateStrategy) {
		let desired = desiredIdentifiers()
		switch strategy {
		case .full:
			updateToolbarFull(to: desired)
		case .diff:
			updateToolbarDiff(to: desired)
		}
		updateCloseFilteredConnectionsButton()

		let targetTitleVisibility: NSWindow.TitleVisibility = chromeState.showsSegmentedToolbar ? .hidden : .visible
		if attachedWindow?.titleVisibility != targetTitleVisibility {
			attachedWindow?.titleVisibility = targetTitleVisibility
		}
	}

	private func updateToolbarFull(to desired: [NSToolbarItem.Identifier]) {
		let oldToolbar = toolbar
		attachedWindow?.toolbar = nil
		oldToolbar?.delegate = nil
		itemCache.removeAll()
		trampolines.removeAll()
		lastSourceIPs = []
		lastAppNames = []
		lastHasInternal = false
		lastSegmentCounts = (active: -1, closed: -1)

		let newToolbar = NSToolbar(identifier: "DashboardToolbar")
		newToolbar.delegate = self
		newToolbar.displayMode = .iconOnly
		toolbar = newToolbar
		attachedWindow?.toolbar = newToolbar

		if toolbar.items.map(\.itemIdentifier) != desired {
			mutateItemsOffline(desired)
		}
		refreshToolbarControls()
	}

	private func updateToolbarDiff(to desired: [NSToolbarItem.Identifier]) {
		guard applyToolbarDiff(to: desired) else { return }
		refreshToolbarControls()
	}

	private func refreshToolbarControls() {
		if cachedControl(.dashSourceIP) != nil {
			repopulateGroupedFilterMenu()
		}
		updatePopupSelection()
		Task { await updateFilteredSegmentLabels() }
	}

	/// Detach the toolbar from the window, edit the items, then re-attach it.
	/// On macOS 27.2 editing a displayed toolbar detaches all item views from
	/// the window; re-assigning `window.toolbar` runs AppKit's working initial
	/// layout. Custom items are reused via `itemCache`, so their control state
	/// survives the swap.
	private func mutateItemsOffline(_ desired: [NSToolbarItem.Identifier]) {
		let window = attachedWindow
		window?.toolbar = nil
		applyToolbarDiff(to: desired)
		window?.toolbar = toolbar
	}

	@discardableResult
	private func applyToolbarDiff(to desired: [NSToolbarItem.Identifier]) -> Bool {
		let desiredIdentifiers = Set(desired)
		var changed = false

		for (index, item) in toolbar.items.enumerated().reversed()
		where !desiredIdentifiers.contains(item.itemIdentifier) {
			toolbar.removeItem(at: index)
			changed = true
		}

		for (desiredIndex, id) in desired.enumerated() where
			!toolbar.items.contains(where: { $0.itemIdentifier == id }) {
			let followingIdentifier = desired.dropFirst(desiredIndex + 1).first { next in
				toolbar.items.contains(where: { $0.itemIdentifier == next })
			}
			let insertionIndex = followingIdentifier.flatMap { next in
				toolbar.items.firstIndex(where: { $0.itemIdentifier == next })
			} ?? toolbar.items.count
			toolbar.insertItem(withItemIdentifier: id, at: insertionIndex)
			changed = true
		}
		return changed
	}

	// MARK: - Model -> Control subscriptions

	private func subscribe() {
		NotificationCenter.default.publisher(for: .reloadDashboard)
			.receive(on: DispatchQueue.main)
			.sink { [weak self] _ in
				guard let self else { return }
				self.updateToolbar(.full)
			}
			.store(in: &cancellables)

		chromeState.$selection
			.receive(on: DispatchQueue.main)
			.sink { [weak self] _ in
				guard let self else { return }
				self.updateToolbar(.full)
				if self.chromeState.selection == .conns, self.cachedControl(.dashSourceIP) != nil {
					self.repopulateGroupedFilterMenu()
					self.updatePopupSelection()
					Task { await self.updateFilteredSegmentLabels() }
				}
			}
			.store(in: &cancellables)

		toolbarState.$configMode.receive(on: DispatchQueue.main).sink { [weak self] mode in
			guard let self, let seg = self.cachedControl(.dashMode) as? NSSegmentedControl else { return }
			seg.selectedSegment = mode.flatMap { self.modes.firstIndex(of: $0) } ?? -1
			seg.isEnabled = mode != nil && !self.switching
		}.store(in: &cancellables)
		toolbarState.$pendingRules.combineLatest(toolbarState.$applyingRules)
			.receive(on: DispatchQueue.main).sink { [weak self] pending, applying in
				guard let self else { return }
				self.updateToolbar(.diff)
				(self.cachedControl(.dashAddRule) as? NSControl)?.isEnabled = !pending && !applying
				(self.cachedControl(.dashUndoRules) as? NSControl)?.isEnabled = !applying
				(self.cachedControl(.dashApplyRules) as? NSControl)?.isEnabled = !applying
			}.store(in: &cancellables)

		chromeState.$proxyContentSegment
			.receive(on: DispatchQueue.main)
			.sink { [weak self] segment in
				guard let self else { return }
				if let seg = self.cachedControl(.dashSegmentedProxies) as? NSSegmentedControl {
					seg.selectedSegment = segment == .proxyList ? 0 : 1
				}
				self.updateToolbar(.diff)
			}
			.store(in: &cancellables)

		chromeState.$ruleContentSegment
			.receive(on: DispatchQueue.main)
			.sink { [weak self] segment in
				guard let self else { return }
				if let seg = self.cachedControl(.dashSegmentedRules) as? NSSegmentedControl {
					seg.selectedSegment = segment == .ruleList ? 0 : 1
				}
				self.updateToolbar(.diff)
			}
			.store(in: &cancellables)

        chromeState.$configContentSegment
            .receive(on: DispatchQueue.main)
            .sink { [weak self] segment in
                guard let self else { return }
                if let control = self.cachedControl(.dashSegmentedConfig) as? NSSegmentedControl {
                    control.selectedSegment = ConfigContentSegment.allCases.firstIndex(of: segment) ?? 0
                }
                self.updateToolbar(.diff)
            }
            .store(in: &cancellables)

		chromeState.$isUpdatingProxyProviders
			.receive(on: DispatchQueue.main)
			.sink { [weak self] updating in
				guard let self else { return }
				(self.cachedControl(.dashUpdateAllProxies) as? NSButton)?.isEnabled = !updating
			}
			.store(in: &cancellables)

		chromeState.$isUpdatingRuleProviders
			.receive(on: DispatchQueue.main)
			.sink { [weak self] updating in
				guard let self else { return }
				(self.cachedControl(.dashUpdateAllRules) as? NSButton)?.isEnabled = !updating
			}
			.store(in: &cancellables)

		toolbarState.$hideProxyNames
			.receive(on: DispatchQueue.main)
			.sink { [weak self] hidden in
				guard let self else { return }
				let item = self.itemCache[.dashHideNames]
				item?.image = NSImage(systemSymbolName: hidden ? "eyeglasses" : "wand.and.stars",
				                      accessibilityDescription: nil)
			}
			.store(in: &cancellables)

		toolbarState.$logFilter
			.receive(on: DispatchQueue.main)
			.sink { [weak self] filter in
				guard let self,
				      let group = self.itemCache[.dashLogFilter] as? NSToolbarItemGroup else { return }
				group.selectedIndex = DashboardToolbarState.LogFilter.allCases.firstIndex(of: filter) ?? 0
			}
			.store(in: &cancellables)

		toolbarState.$logLevel
			.receive(on: DispatchQueue.main)
			.sink { [weak self] level in
				guard let self,
				      let group = self.itemCache[.dashLogLevel] as? NSToolbarItemGroup,
				      let index = self.logLevels.firstIndex(of: level) else { return }
				group.selectedIndex = index
			}
			.store(in: &cancellables)

		toolbarState.$connShowClosed
			.receive(on: DispatchQueue.main)
			.sink { [weak self] showClosed in
				guard let self else { return }
				(self.cachedControl(.dashSegmentedConns) as? NSSegmentedControl)?.selectedSegment = showClosed ? 1 : 0
				if self.chromeState.selection == .conns {
					self.updateToolbar(.diff)
				}
				self.updateCloseFilteredConnectionsButton()
			}
			.store(in: &cancellables)

		Publishers.CombineLatest3(toolbarState.$connAppFilter, toolbarState.$connSourceIPFilter, toolbarState.$connInternalFilter)
			.receive(on: DispatchQueue.main)
			.sink { [weak self] _, _, _ in
				guard let self else { return }
				self.updatePopupSelection()
				self.updateCloseFilteredConnectionsButton()
				Task { await self.updateFilteredSegmentLabels() }
			}
			.store(in: &cancellables)

		toolbarState.$searchText
			.receive(on: DispatchQueue.main)
			.sink { [weak self] _ in
				guard let self else { return }
				if self.chromeState.selection == .conns {
					self.updateToolbar(.diff)
				}
				self.updateCloseFilteredConnectionsButton()
				Task { await self.updateFilteredSegmentLabels() }
			}
			.store(in: &cancellables)

		connsStorage.$isPaused
			.receive(on: DispatchQueue.main)
			.sink { [weak self] paused in
				guard let self else { return }
				let item = self.itemCache[.dashPauseRefresh]
				item?.image = NSImage(systemSymbolName: paused ? "play.fill" : "pause.circle",
				                      accessibilityDescription: nil)
			}
			.store(in: &cancellables)

		Publishers.CombineLatest(connsStorage.$conns, connsStorage.$closedConns)
			.receive(on: DispatchQueue.main)
			.sink { [weak self] _ in
				guard let self else { return }
				let allConns = self.connsStorage.conns + self.connsStorage.closedConns
				let resolver = DashboardManager.shared.appNameResolver
				Task {
					self.cachedAppNames = await resolver.buildNameMap(for: allConns)
					var map: [String: (String, String)] = [:]
					for conn in allConns {
						let path = conn.metadata.processPath
						if map[self.cachedAppNames[path] ?? conn.metadata.process] == nil {
							map[self.cachedAppNames[path] ?? conn.metadata.process] = (path, conn.metadata.process)
						}
					}
					self.cachedAppToPath = map
					await self.updateFilteredSegmentLabels()
					self.updateCloseFilteredConnectionsButton()
					// Rebuild cachedIcons from actor (which caches by appName internally)
					var icons: [String: NSImage] = [:]
					for (app, (path, process)) in self.cachedAppToPath {
						if let icon = await resolver.appIcon(processPath: path, process: process) {
							icons[app] = icon
						}
					}
					self.cachedIcons = icons
				}
				if self.chromeState.selection == .conns,
				   self.hasConnsData != self.toolbar.items.contains(where: { $0.itemIdentifier == .dashSourceIP }) {
					self.updateToolbar(.diff)
				}
			}
			.store(in: &cancellables)
	}

	// MARK: - Control helpers

	private func cachedControl(_ id: NSToolbarItem.Identifier) -> NSView? {
		guard toolbar.items.contains(where: { $0.itemIdentifier == id }) else { return nil }
		return itemCache[id]?.view
	}

	private func closeFilteredConnectionsButton() -> NSButton? {
		cachedControl(.dashCloseFilteredConns) as? NSButton
	}

	private func updateConnsSegmentLabels() {
		Task { await updateFilteredSegmentLabels() }
	}

	private func updateFilteredSegmentLabels() async {
		let keyword = toolbarState.searchText
		let appFilter = toolbarState.connAppFilter
		let ipFilter = toolbarState.connSourceIPFilter
		let internalFilter = toolbarState.connInternalFilter
		let active = filteredCount(conns: connsStorage.conns, keyword: keyword, sourceIP: ipFilter, appFilter: appFilter, internalFilter: internalFilter)
		let closed = filteredCount(conns: connsStorage.closedConns, keyword: keyword, sourceIP: ipFilter, appFilter: appFilter, internalFilter: internalFilter)
		let counts = (active: active, closed: closed)
		guard counts != lastSegmentCounts,
		      let seg = cachedControl(.dashSegmentedConns) as? NSSegmentedControl else { return }
		lastSegmentCounts = counts
		seg.setLabel("\(NSLocalizedString("Active", comment: "")) \(counts.active)", forSegment: 0)
		seg.setLabel("\(NSLocalizedString("Closed", comment: "")) \(counts.closed)", forSegment: 1)
	}

	private func filteredCount(conns: [DBConnection], keyword: String, sourceIP: String, appFilter: String, internalFilter: Bool) -> Int {
		conns.filter {
			connectionMatches($0, keyword: keyword, sourceIP: sourceIP, appFilter: appFilter, internalFilter: internalFilter)
		}.count
	}

	private func connectionMatches(_ conn: DBConnection, keyword: String, sourceIP: String, appFilter: String, internalFilter: Bool) -> Bool {
		if internalFilter {
			let isInner = conn.metadata.type == "Inner" || "\(conn.metadata.sourceIP):\(conn.metadata.sourcePort)" == ":0"
			guard isInner else { return false }
		}
		guard conn.matches(keyword: keyword, sourceIP: sourceIP) else { return false }
		if !appFilter.isEmpty {
			let name = cachedAppNames[conn.metadata.processPath] ?? conn.metadata.process
			guard name == appFilter else { return false }
		}
		return true
	}

	private func updateCloseFilteredConnectionsButton() {
		guard let button = closeFilteredConnectionsButton() else { return }
		let matchCount = filteredCount(
			conns: connsStorage.conns,
			keyword: toolbarState.searchText,
			sourceIP: toolbarState.connSourceIPFilter,
			appFilter: toolbarState.connAppFilter,
			internalFilter: toolbarState.connInternalFilter
		)
		button.isEnabled = hasConnectionSearch && !toolbarState.connShowClosed && !isClosingFilteredConnections && matchCount > 0
	}

	private func closeFilteredConnections() {
		guard hasConnectionSearch, !toolbarState.connShowClosed, !isClosingFilteredConnections else { return }
		let ids = connsStorage.conns.compactMap { conn in
			connectionMatches(
				conn,
				keyword: toolbarState.searchText,
				sourceIP: toolbarState.connSourceIPFilter,
				appFilter: toolbarState.connAppFilter,
				internalFilter: toolbarState.connInternalFilter
			) ? conn.id : nil
		}
		guard !ids.isEmpty else { return }

		isClosingFilteredConnections = true
		updateCloseFilteredConnectionsButton()
		Task {
			for id in ids {
				await ApiRequest.closeConnection(id)
			}
			self.isClosingFilteredConnections = false
			self.updateCloseFilteredConnectionsButton()
		}
	}

	private func updatePopupSelection() {
		guard let popup = cachedControl(.dashSourceIP) as? NSPopUpButton, let menu = popup.menu else { return }
		if toolbarState.connInternalFilter {
			if popup.itemTitles.contains("Inner") {
				popup.selectItem(withTitle: "Inner")
			} else {
				menu.addItem(withTitle: "Inner", action: nil, keyEquivalent: "")
				popup.selectItem(withTitle: "Inner")
			}
		} else if !toolbarState.connAppFilter.isEmpty {
			let title = toolbarState.connAppFilter
			if popup.itemTitles.contains(title) {
				popup.selectItem(withTitle: title)
			} else {
				let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
				if title == "Unknown" {
					let icon = NSWorkspace.shared.icon(for: .unixExecutable)
					icon.size = AppNameResolver.iconSize
					item.image = icon
			} else if let icon = cachedIcons[title] {
					item.image = icon
				} else {
					let icon = NSWorkspace.shared.icon(for: .unixExecutable)
					icon.size = AppNameResolver.iconSize
					item.image = icon
				}
				menu.addItem(item)
				popup.selectItem(withTitle: title)
			}
		} else if !toolbarState.connSourceIPFilter.isEmpty {
			let title = toolbarState.connSourceIPFilter
			if popup.itemTitles.contains(title) {
				popup.selectItem(withTitle: title)
			} else {
				menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
				popup.selectItem(withTitle: title)
			}
		} else {
			popup.selectItem(at: 0)
		}
		popup.toolTip = popup.titleOfSelectedItem
	}

	private func appToPathForCurrentFilter() -> (String, String)? {
		let target = toolbarState.connAppFilter
		guard !target.isEmpty else { return nil }
		return cachedAppToPath[target]
	}

	private func repopulateGroupedFilterMenu() {
		guard let popup = cachedControl(.dashSourceIP) as? NSPopUpButton, let menu = popup.menu else { return }
		var sourceIPs = connsStorage.allSourceIPs
		var appNames = Array(Set(cachedAppNames.values)).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
		var hasInternal = (connsStorage.conns + connsStorage.closedConns).contains { $0.metadata.type == "Inner" || "\($0.metadata.sourceIP):\($0.metadata.sourcePort)" == ":0" }
		if !toolbarState.connSourceIPFilter.isEmpty && !sourceIPs.contains(toolbarState.connSourceIPFilter) {
			sourceIPs.append(toolbarState.connSourceIPFilter)
			sourceIPs.sort()
		}
		if !toolbarState.connAppFilter.isEmpty && !appNames.contains(toolbarState.connAppFilter) {
			appNames.append(toolbarState.connAppFilter)
			appNames.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
			if let idx = appNames.firstIndex(of: "Unknown"), idx != appNames.count - 1 {
				let unknown = appNames.remove(at: idx)
				appNames.append(unknown)
			}
		}
		if toolbarState.connInternalFilter { hasInternal = true }
		lastSourceIPs = sourceIPs
		lastAppNames = appNames
		lastHasInternal = hasInternal
		menu.removeAllItems()
		menu.addItem(withTitle: NSLocalizedString("All", comment: ""), action: nil, keyEquivalent: "")
		if hasInternal {
			menu.addItem(withTitle: "Inner", action: nil, keyEquivalent: "")
		}
		if !sourceIPs.isEmpty {
			if #available(macOS 14.0, *) {
				menu.addItem(.sectionHeader(title: "Source IP"))
			} else {
				let header = NSMenuItem(title: "Source IP", action: nil, keyEquivalent: "")
				header.isEnabled = false
				menu.addItem(header)
			}
			for ip in sourceIPs {
				menu.addItem(withTitle: ip, action: nil, keyEquivalent: "")
			}
		}
		if !appNames.isEmpty {
			if #available(macOS 14.0, *) {
				menu.addItem(.sectionHeader(title: "Applications"))
			} else {
				let header = NSMenuItem(title: "Applications", action: nil, keyEquivalent: "")
				header.isEnabled = false
				menu.addItem(header)
			}
			for app in appNames {
				let item = NSMenuItem(title: app, action: nil, keyEquivalent: "")
				if app == "Unknown" {
					let icon = NSWorkspace.shared.icon(for: .unixExecutable)
					icon.size = AppNameResolver.iconSize
					item.image = icon
			} else if let icon = cachedIcons[app] {
					item.image = icon
				} else {
					let icon = NSWorkspace.shared.icon(for: .unixExecutable)
					icon.size = AppNameResolver.iconSize
					item.image = icon
				}
				menu.addItem(item)
			}
		}
		updatePopupSelection()
	}

	private func repopulateSourceIPMenu() {
		repopulateGroupedFilterMenu()
	}

	func menuNeedsUpdate(_ menu: NSMenu) {
		guard let popup = cachedControl(.dashSourceIP) as? NSPopUpButton, popup.menu == menu else { return }
		repopulateGroupedFilterMenu()
	}

	// MARK: - Item builders

	private func makeTrampoline(_ handler: @escaping () -> Void) -> ActionTrampoline {
		let t = ActionTrampoline(handler)
		trampolines.append(t)
		return t
	}

	private func wrappedItem(id: NSToolbarItem.Identifier, label: String, view: NSView) -> NSToolbarItem {
		let item = NSToolbarItem(itemIdentifier: id)
		item.label = label
		item.paletteLabel = label
		item.view = view
		return item
	}

	private func item(for identifier: NSToolbarItem.Identifier) -> NSToolbarItem? {
		if let cached = itemCache[identifier] { return cached }

		let item: NSToolbarItem?
		switch identifier {
		case .dashMode:
			item = makeSegmentedItem(id: identifier, titles: modes.map(\.name),
				selectedIndex: toolbarState.configMode.flatMap { modes.firstIndex(of: $0) } ?? -1) { [weak self] index in
				guard let self, self.modes.indices.contains(index), !self.switching,
				      let previous = self.toolbarState.configMode else { return }
				let mode = self.modes[index]
				guard mode != previous else { return }
				self.switching = true
				(self.cachedControl(.dashMode) as? NSControl)?.isEnabled = false
				Task { @MainActor in
					let success = await AppDelegate.shared.switchProxyMode(mode: mode)
					self.switching = false
					self.toolbarState.configMode = success ? mode : previous
				}
			}
			(item?.view as? NSControl)?.isEnabled = toolbarState.configMode != nil
		case .dashUndoRules, .dashApplyRules:
			let apply = identifier == .dashApplyRules
			let trampoline = makeTrampoline { [weak self] in
				if apply { self?.toolbarState.applyRules?() } else { self?.toolbarState.undoRules?() }
			}
			let button = NSButton(title: apply ? "应用" : "撤销", target: trampoline, action: #selector(ActionTrampoline.fire))
			button.bezelStyle = .texturedRounded
			item = wrappedItem(id: identifier, label: button.title, view: button)
		case .dashSegmentedProxies:
			item = makeSegmentedItem(id: .dashSegmentedProxies,
			                         titles: ProxyContentSegment.allCases.map(\.title),
			                         selectedIndex: chromeState.proxyContentSegment == .proxyList ? 0 : 1) { [weak self] index in
				self?.chromeState.proxyContentSegment = index == 0 ? .proxyList : .proxyProviders
			}
		case .dashSegmentedRules:
			item = makeSegmentedItem(id: .dashSegmentedRules,
			                         titles: RuleContentSegment.allCases.map(\.title),
			                         selectedIndex: chromeState.ruleContentSegment == .ruleList ? 0 : 1) { [weak self] index in
				self?.chromeState.ruleContentSegment = index == 0 ? .ruleList : .ruleProviders
			}
        case .dashSegmentedConfig:
            item = makeSegmentedItem(id: .dashSegmentedConfig,
                                     titles: ConfigContentSegment.allCases.map(\.title),
                                     selectedIndex: ConfigContentSegment.allCases.firstIndex(of: chromeState.configContentSegment) ?? 0) { [weak self] index in
                guard ConfigContentSegment.allCases.indices.contains(index) else { return }
                self?.chromeState.configContentSegment = ConfigContentSegment.allCases[index]
            }
		case .dashSegmentedConns:
			let seg = NSSegmentedControl(labels: [
				"\(NSLocalizedString("Active", comment: "")) \(connsStorage.conns.count)",
				"\(NSLocalizedString("Closed", comment: "")) \(connsStorage.closedConns.count)",
			], trackingMode: .selectOne, target: makeTrampoline { [weak self] in
				guard let self,
				      let seg = self.cachedControl(.dashSegmentedConns) as? NSSegmentedControl else { return }
				self.toolbarState.connShowClosed = seg.selectedSegment == 1
			}, action: #selector(ActionTrampoline.fire))
			seg.selectedSegment = toolbarState.connShowClosed ? 1 : 0
			item = wrappedItem(id: identifier,
			                   label: NSLocalizedString("Connections", comment: ""),
			                   view: seg)
		case .dashUpdateAllProxies:
			let trampoline = makeTrampoline { [weak self] in
				guard let self else { return }
				Task { await self.chromeState.updateAllProxyProviders() }
			}
			let button = NSButton(image: NSImage(systemSymbolName: "arrow.clockwise",
			                                     accessibilityDescription: nil) ?? NSImage(),
			                      target: trampoline,
			                      action: #selector(ActionTrampoline.fire))
			button.isBordered = true
			button.bezelStyle = .texturedRounded
			button.isEnabled = !chromeState.isUpdatingProxyProviders
			item = wrappedItem(id: identifier,
			                   label: NSLocalizedString("Update All", comment: ""),
			                   view: button)
		case .dashAddRule:
			let label = "添加规则"
			let trampoline = makeTrampoline { [weak self] in
				guard let window = self?.attachedWindow else { return }
				LocalRuleEditor.open(on: window, new: LocalRule())
			}
			let button = NSButton(image: NSImage(systemSymbolName: "plus",
			                                     accessibilityDescription: label) ?? NSImage(),
			                      target: trampoline, action: #selector(ActionTrampoline.fire))
			button.bezelStyle = .texturedRounded
			button.isEnabled = !toolbarState.pendingRules
			button.toolTip = label
			item = wrappedItem(id: identifier, label: label, view: button)
		case .dashUpdateAllRules:
			let trampoline = makeTrampoline { [weak self] in
				guard let self else { return }
				Task { await self.chromeState.updateAllRuleProviders() }
			}
			let button = NSButton(image: NSImage(systemSymbolName: "arrow.clockwise",
			                                     accessibilityDescription: nil) ?? NSImage(),
			                      target: trampoline,
			                      action: #selector(ActionTrampoline.fire))
			button.isBordered = true
			button.bezelStyle = .texturedRounded
			button.isEnabled = !chromeState.isUpdatingRuleProviders
			item = wrappedItem(id: identifier,
			                   label: NSLocalizedString("Update All", comment: ""),
			                   view: button)
		case .dashHideNames:
			let trampoline = makeTrampoline { [weak self] in
				guard let self else { return }
				self.toolbarState.hideNamesToggled()
			}
			let button = NSButton(image: NSImage(systemSymbolName: toolbarState.hideProxyNames ? "eyeglasses" : "wand.and.stars",
			                                     accessibilityDescription: nil) ?? NSImage(),
			                      target: trampoline,
			                      action: #selector(ActionTrampoline.fire))
			button.isBordered = true
			button.bezelStyle = .texturedRounded
			item = wrappedItem(id: identifier,
			                   label: NSLocalizedString("Hide Names", comment: ""),
			                   view: button)
		case .dashSearch:
			let searchItem = NSSearchToolbarItem(itemIdentifier: .dashSearch)
			searchItem.resignsFirstResponderWithCancel = true
			searchItem.searchField.delegate = self
			searchItem.searchField.stringValue = toolbarState.searchText
			searchItem.toolTip = NSLocalizedString("Search", comment: "")
			item = searchItem
		case .dashPauseRefresh:
			let trampoline = makeTrampoline { [weak self] in
				guard let self else { return }
				self.connsStorage.isPaused.toggle()
			}
			let button = NSButton(image: NSImage(systemSymbolName: connsStorage.isPaused ? "play.fill" : "pause.circle",
			                                     accessibilityDescription: nil) ?? NSImage(),
			                      target: trampoline,
			                      action: #selector(ActionTrampoline.fire))
			button.isBordered = true
			button.bezelStyle = .texturedRounded
			item = wrappedItem(id: identifier,
			                   label: connsStorage.isPaused
			                       ? NSLocalizedString("Resume Refresh", comment: "")
			                       : NSLocalizedString("Pause Refresh", comment: ""),
			                   view: button)
		case .dashStopAll:
			let trampoline = makeTrampoline { [weak self] in
				guard let self else { return }
				self.toolbarState.stopConns()
			}
			let button = NSButton(image: NSImage(systemSymbolName: "stop.circle.fill",
			                                     accessibilityDescription: nil) ?? NSImage(),
			                      target: trampoline,
			                      action: #selector(ActionTrampoline.fire))
			button.isBordered = true
			button.bezelStyle = .texturedRounded
			item = wrappedItem(id: identifier,
			                   label: NSLocalizedString("Stop All", comment: ""),
			                   view: button)
		case .dashCloseFilteredConns:
			let trampoline = makeTrampoline { [weak self] in
				self?.closeFilteredConnections()
			}
			let button = NSButton(image: NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: nil) ?? NSImage(),
			                       target: trampoline,
			                       action: #selector(ActionTrampoline.fire))
			button.isBordered = true
			button.bezelStyle = .texturedRounded
			button.setAccessibilityLabel(NSLocalizedString("Close Filtered Connections", comment: ""))
			button.toolTip = NSLocalizedString("Close All Filtered Connections", comment: "")
			button.isEnabled = hasConnectionSearch && !toolbarState.connShowClosed && !isClosingFilteredConnections && filteredCount(
				conns: connsStorage.conns,
				keyword: toolbarState.searchText,
				sourceIP: toolbarState.connSourceIPFilter,
				appFilter: toolbarState.connAppFilter,
				internalFilter: toolbarState.connInternalFilter
			) > 0

			item = wrappedItem(id: identifier,
			                   label: NSLocalizedString("Close Filtered Connections", comment: ""),
			                   view: button)
		case .dashSourceIP:
			let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 160, height: 26), pullsDown: false)
			popup.addItem(withTitle: NSLocalizedString("All", comment: ""))
			popup.menu?.delegate = self
			popup.translatesAutoresizingMaskIntoConstraints = false
			popup.widthAnchor.constraint(equalToConstant: 160).isActive = true
			popup.target = makeTrampoline { [weak self] in
				guard let self,
				      let popup = self.cachedControl(.dashSourceIP) as? NSPopUpButton,
				      let title = popup.selectedItem?.title else { return }
				if title == NSLocalizedString("All", comment: "") {
					self.toolbarState.connSourceIPFilter = ""
					self.toolbarState.connAppFilter = ""
					self.toolbarState.connInternalFilter = false
				} else if title == "Inner" {
					self.toolbarState.connInternalFilter = true
					self.toolbarState.connSourceIPFilter = ""
					self.toolbarState.connAppFilter = ""
				} else if self.lastSourceIPs.contains(title) {
					self.toolbarState.connSourceIPFilter = title
					self.toolbarState.connAppFilter = ""
					self.toolbarState.connInternalFilter = false
				} else if self.lastAppNames.contains(title) {
					self.toolbarState.connAppFilter = title
					self.toolbarState.connSourceIPFilter = ""
					self.toolbarState.connInternalFilter = false
				}
			}
			popup.action = #selector(ActionTrampoline.fire)
			if toolbarState.connInternalFilter {
				popup.selectItem(withTitle: "Inner")
			} else if !toolbarState.connAppFilter.isEmpty {
				popup.selectItem(withTitle: toolbarState.connAppFilter)
			} else if !toolbarState.connSourceIPFilter.isEmpty {
				popup.selectItem(withTitle: toolbarState.connSourceIPFilter)
			}
			item = wrappedItem(id: identifier,
			                   label: NSLocalizedString("Source IP", comment: ""),
			                   view: popup)
		case .dashLogFilter:
			let titles = DashboardToolbarState.LogFilter.allCases.map(\.rawValue)
			let group = NSToolbarItemGroup(itemIdentifier: identifier,
			                               titles: titles,
			                               selectionMode: .selectOne,
			                               labels: titles,
			                               target: makeTrampoline { [weak self] in
			                               	guard let self,
			                               	      let group = self.itemCache[.dashLogFilter] as? NSToolbarItemGroup,
			                               	      case let index = group.selectedIndex,
			                               	      index >= 0,
			                               	      index < DashboardToolbarState.LogFilter.allCases.count else { return }
			                               	self.toolbarState.updateLogFilter(DashboardToolbarState.LogFilter.allCases[index])
			                               },
			                               action: #selector(ActionTrampoline.fire))
			group.controlRepresentation = .collapsed
			group.selectedIndex = DashboardToolbarState.LogFilter.allCases.firstIndex(of: toolbarState.logFilter) ?? 0
			group.label = NSLocalizedString("Log Filter", comment: "")
			item = group
		case .dashLogLevel:
			let levels = logLevels
			let titles = levels.map { $0.rawValue.capitalized }
			let group = NSToolbarItemGroup(itemIdentifier: identifier,
			                               titles: titles,
			                               selectionMode: .selectOne,
			                               labels: titles,
			                               target: makeTrampoline { [weak self] in
			                               	guard let self,
			                               	      let group = self.itemCache[.dashLogLevel] as? NSToolbarItemGroup,
			                               	      case let index = group.selectedIndex,
			                               	      index >= 0,
			                               	      index < levels.count else { return }
			                               	self.toolbarState.updateLogLevel(levels[index])
			                               },
			                               action: #selector(ActionTrampoline.fire))
			group.controlRepresentation = .collapsed
			group.selectedIndex = levels.firstIndex(of: toolbarState.logLevel) ?? 1
			group.label = NSLocalizedString("Log Level", comment: "")
			item = group
		default:
			// System identifiers are vended by AppKit itself; nil is required.
			item = nil
		}
		if let item {
			itemCache[identifier] = item
		}
		return item
	}

	private func makeSegmentedItem(id: NSToolbarItem.Identifier,
	                               titles: [String],
	                               selectedIndex: Int,
	                               onSelect: @escaping (Int) -> Void) -> NSToolbarItem {
		let trampoline = makeTrampoline { [weak self] in
			guard let self, let seg = self.cachedControl(id) as? NSSegmentedControl else { return }
			onSelect(seg.selectedSegment)
		}
		let segment = NSSegmentedControl(labels: titles,
		                                 trackingMode: .selectOne,
		                                 target: trampoline,
		                                 action: #selector(ActionTrampoline.fire))
		segment.selectedSegment = selectedIndex
		return wrappedItem(id: id, label: titles.first ?? "", view: segment)
	}
}

// MARK: - NSToolbarDelegate

extension DashboardToolbarController: NSToolbarDelegate {
	func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
		desiredIdentifiers()
	}

	func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
		[
			.toggleSidebar, .sidebarTrackingSeparator,
			.dashSegmentedProxies, .dashSegmentedRules, .dashSegmentedConns, .dashSegmentedConfig,
			.dashAddRule,
			.dashMode, .dashUndoRules, .dashApplyRules,
			.dashUpdateAllProxies, .dashUpdateAllRules, .dashHideNames, .dashSearch,
			.dashPauseRefresh, .dashCloseFilteredConns, .dashStopAll, .dashSourceIP, .dashLogFilter, .dashLogLevel,
			.flexibleSpace, .space,
		]
	}

	func toolbar(_ toolbar: NSToolbar,
	             itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
	             willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
		item(for: itemIdentifier)
	}
}

// MARK: - Search field live updates

extension DashboardToolbarController: NSSearchFieldDelegate {
	func controlTextDidChange(_ obj: Notification) {
		guard let field = obj.object as? NSSearchField else { return }
		toolbarState.searchText = field.stringValue
	}
}

// MARK: - Target/Action trampoline

@MainActor
private final class ActionTrampoline: NSObject {
	private let handler: () -> Void

	init(_ handler: @escaping () -> Void) {
		self.handler = handler
		super.init()
	}

	@objc func fire() {
		handler()
	}
}
