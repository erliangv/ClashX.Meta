//
//  RulesView.swift
//  ClashX Dashboard
//
//

import SwiftUI
import Yams

struct RulesView: View {
	@State private var rows = [RuleLayout.Row]()
	@State private var layout = RuleLayout()
	@State private var original = [LocalRule]()
	@State private var profile = ""
	@State private var selected: String?
	@State private var busy = false
	@State private var generation = 0
	@State private var error = ""

	struct Draft {
		let initialRows: [RuleLayout.Row]
		let initialItems: [ClashRule]
		let profile: String
		let original: [LocalRule]
		let initial: RuleLayout
		let rows: [RuleLayout.Row]
		let items: [ClashRule]
		let next: [LocalRule]
		let order: RuleLayout
	}

	private func undo() {
		guard !busy, let draft = toolbarState.ruleDraft else { return }
		rows = draft.initialRows
		ruleItems = draft.initialItems
		toolbarState.ruleDraft = nil
		toolbarState.pendingRules = false
		if profile != ConfigManager.selectConfigName || original != LocalRule.saved { Task { await loadRules() } }
	}

	private func applyChanges() {
		guard !busy, let draft = toolbarState.ruleDraft else { return }
		busy = true
		toolbarState.applyingRules = true
		Task {
			defer { busy = false; toolbarState.applyingRules = false }
			if let message = await ConfigReloadManager.shared.saveRules(draft.next, profile: draft.profile,
				original: draft.original, layout: draft.order, previous: draft.initial) {
				error = message
				return
			}
			original = draft.next
			layout = draft.order
			toolbarState.ruleDraft = nil
			toolbarState.pendingRules = false
		}
	}

	private func change(_ index: Int, move: Int = 0, delete: Bool = false) {
		guard !busy, rows.indices.contains(index) else { return }
		let row = rows[index]
		let initialRows = toolbarState.ruleDraft?.initialRows ?? rows
		let initialItems = toolbarState.ruleDraft?.initialItems ?? ruleItems
		generation += 1
		var next = toolbarState.ruleDraft?.next ?? original
		var order = toolbarState.ruleDraft?.order ?? layout
		if move != 0 {
			guard rows.indices.contains(index + move) else { return }
			order.swap(row.key, rows[index + move].key)
		} else if let local = row.local, let i = next.firstIndex(where: { $0.id == local.id }) {
			if delete { next.remove(at: i) } else { next[i].enabled.toggle() }
		} else if row.enabled { order.disabled.insert(row.key) }
		else { order.disabled.remove(row.key) }
		if move != 0 {
			rows.swapAt(index, index + move)
			ruleItems.swapAt(index, index + move)
		} else if delete {
			rows.remove(at: index)
			ruleItems.remove(at: index)
		} else {
			rows[index].enabled.toggle()
		}
		let dirty = next != original || order != layout
		toolbarState.ruleDraft = dirty ? Draft(initialRows: initialRows, initialItems: initialItems,
			profile: profile, original: original, initial: layout,
			rows: rows, items: ruleItems, next: next, order: order) : nil
		if toolbarState.pendingRules != dirty { toolbarState.pendingRules = dirty }
	}

	@ViewBuilder private func line(_ rule: ClashRule, index: Int) -> some View {
		if rows.indices.contains(index) {
			let row = rows[index]
			HStack(spacing: 0) {
				Toggle("启用规则", isOn: Binding(get: { row.enabled }, set: { _ in change(index) }))
					.toggleStyle(.checkbox).labelsHidden().padding(.leading, 10)
				RuleItemView(index: index + 1, rule: rule, columnWidths: columnWidths)
					.opacity(row.enabled ? 1 : 0.45)
					.contentShape(Rectangle()).onTapGesture { selected = row.key }
				if selected == row.key && searchString.isEmpty {
					Button { change(index, move: -1) } label: { Image(systemName: "arrow.up") }
						.disabled(index == 0).help("上移").padding(.trailing, 4)
					Button { change(index, move: 1) } label: { Image(systemName: "arrow.down") }
						.disabled(index == rows.count - 1).help("下移").padding(.trailing, 8)
				}
			}
			.disabled(busy)
			.background(selected == row.key ? Color.accentColor.opacity(0.12) : Color.clear)
			.contextMenu {
				if let local = row.local {
					Button("编辑规则…") {
						if let window = NSApp.keyWindow { LocalRuleEditor.open(on: window, new: local) }
					}
					.disabled(toolbarState.pendingRules)
					Button("删除规则", role: .destructive) { change(index, delete: true) }
				}
			}
		} else { RuleItemView(index: index + 1, rule: rule, columnWidths: columnWidths) }
	}
	
	@State var ruleItems = [ClashRule]()
	@State private var columnWidths = RuleColumnWidths(ruleItems: [])
	
	@EnvironmentObject var toolbarState: DashboardToolbarState
	@State private var searchString: String = ""
	
	
	var rules: [EnumeratedSequence<[ClashRule]>.Element] {
		if searchString.isEmpty {
			return Array(ruleItems.enumerated())
		} else {
			let matches = Set(ruleItems.filtered(searchString, for: ["type", "payload", "proxy"]).map(\.id))
			return ruleItems.enumerated().filter { matches.contains($0.element.id) }
		}
	}
	
	
	var body: some View {
		// Materialize the filtered rows once per render, not once per visible divider.
		let visibleRules = rules
		let lastIndex = visibleRules.last?.offset ?? -1

		ScrollView {
			LazyVStack(spacing: 0) {
				ForEach(visibleRules, id: \.element.id) { item in
					line(item.element, index: item.offset)
					if item.offset < lastIndex {
						Divider().opacity(0.3)
					}
				}
			}
			.clipShape(RoundedRectangle(cornerRadius: DashboardTheme.cardCornerRadius))
			.overlay(
				RoundedRectangle(cornerRadius: DashboardTheme.cardCornerRadius)
					.stroke(DashboardTheme.cardBorder, lineWidth: DashboardTheme.cardBorderWidth)
			)
			.padding(DashboardTheme.spacingPage)
		}
		.background(DashboardTheme.pageBackground)
		.alert("规则未应用", isPresented: Binding(get: { !error.isEmpty }, set: { if !$0 { error = "" } })) {
			Button("好") { error = "" }
		} message: { Text(error) }
		.onReceive(NotificationCenter.default.publisher(for: .reloadDashboard)) { _ in
			guard !busy, !toolbarState.pendingRules else { return }
			Task { await loadRules() }
		}
		.onDisappear {
			toolbarState.applyRules = nil
			toolbarState.undoRules = nil
		}
		.onAppear {
			toolbarState.applyRules = applyChanges
			toolbarState.undoRules = undo
			searchString = toolbarState.searchText
		}
		.onChange(of: toolbarState.searchText) { newValue in
			searchString = newValue
		}
		.task {
			await loadRules()
		}
	}
	
	func loadRules() async {
		if let draft = toolbarState.ruleDraft, draft.profile == ConfigManager.selectConfigName, RemoteControlManager.selectConfig == nil {
			profile = draft.profile
			original = draft.original
			layout = draft.initial
			rows = draft.rows
			ruleItems = draft.items
			columnWidths = RuleColumnWidths(ruleItems: draft.items)
			return
		}
		toolbarState.ruleDraft = nil
		toolbarState.pendingRules = false
		generation += 1
		let token = generation
		let name = ConfigManager.selectConfigName
		let saved = LocalRule.saved
		let order = RuleLayout.load(name)
		async let providerResponse = ApiRequest.requestRuleProviderList()
		async let rulesResponse = ApiRequest.getRules()
		
		let providerRuleCounts = await providerResponse.allProviders.values.reduce(into: [ClashProviderName: Int]()) {
			$0[$1.name] = $1.ruleCount
		}
		var items = await rulesResponse
		var editable = [RuleLayout.Row]()
		if RemoteControlManager.selectConfig == nil, let path = await ApiRequest.findConfigPath(configName: name) {
			let source = await Task.detached {
				guard let text = try? ConfigOverride.readConfigText(at: URL(fileURLWithPath: path)),
					  let node = try? Yams.compose(yaml: text) else { return [RuleLayout.Row]() }
				return (try? order.rows(saved, profile: name, yaml: node)) ?? []
			}.value
			if source.filter(\.enabled).count == items.count {
				editable = source
				var active = items.makeIterator()
				items = source.map { row in
					if row.enabled, let live = active.next() { return live }
					var parts = row.line.components(separatedBy: ",")
					let kind = parts.removeFirst()
					while ["no-resolve", "src"].contains(parts.last ?? "") { parts.removeLast() }
					let target = parts.popLast()
					return ClashRule(type: kind, payload: parts.joined(separator: ","), proxy: target)
				}
			}
		}
		guard token == generation, !Task.isCancelled, name == ConfigManager.selectConfigName else { return }
		profile = name
		layout = order
		original = saved
		rows = editable
		
		items.indices.forEach { index in
			guard let payload = items[index].payload,
				  let ruleCount = providerRuleCounts[payload] else { return }
			items[index].size = ruleCount
		}
		
		guard !Task.isCancelled else { return }
		columnWidths = RuleColumnWidths(ruleItems: items)
		ruleItems = items
	}
}
