import SwiftUI
import Yams
import Network

struct RuleLayout: Codable, Equatable {
    var disabled = Set<String>()
    // Only store changed slots. Removed subscription entries never reappear.
    var slots = [String: String]()
    static func load(_ profile: String) -> Self {
        guard let data = UserDefaults.standard.data(forKey: "ruleLayout.v1." + profile),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value
    }
    func save(_ profile: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: "ruleLayout.v1." + profile)
    }

    struct Row {
        let key: String
        let line: String
        let local: LocalRule?
        var enabled: Bool
    }

    func rows(_ rules: [LocalRule], profile: String, yaml: Node) throws -> [Row] {
        let groups = Set(yaml["proxy-groups"]?.sequence?.compactMap { $0["name"]?.string } ?? [])
        var base = [Row]()
        for rule in rules where rule.profile == nil || rule.profile == profile {
            guard rule.valid else { throw CocoaError(.fileReadCorruptFile) }
            guard LocalRule.builtins.contains(rule.target) || groups.contains(rule.target) else { continue }
            base.append(Row(key: rule.id.uuidString, line: "\(rule.kind),\(rule.value),\(rule.target)",
                            local: rule, enabled: rule.enabled))
        }
        var counts = [String: Int]()
        for node in yaml["rules"]?.sequence ?? [] {
            guard let line = node.string else { throw CocoaError(.fileReadCorruptFile) }
            counts[line, default: 0] += 1
            let key = "\(counts[line]!)|\(line)"
            base.append(Row(key: key, line: line, local: nil, enabled: !disabled.contains(key)))
        }
        guard !slots.isEmpty else { return base }
        let lookup = Dictionary(uniqueKeysWithValues: base.map { ($0.key, $0) })
        let ordered = base.map { row -> Row in
            var key = slots[row.key] ?? row.key
            var visited = Set<String>()
            while lookup[key] == nil, visited.insert(key).inserted, let next = slots[key] { key = next }
            return lookup[key] ?? row
        }
        return Set(ordered.map(\.key)).count == base.count ? ordered : base
    }

    mutating func swap(_ a: String, _ b: String) {
        let x = slots.first { $0.value == a }?.key ?? a
        let y = slots.first { $0.value == b }?.key ?? b
        slots[x] = x == b ? nil : b
        slots[y] = y == a ? nil : a
    }
}

struct LocalRule: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var kind = "DOMAIN"
    var value = ""
    var target = "DIRECT"
    var profile: String?
    var temporary = false
    var enabled = true

    static let types = ["DOMAIN", "DOMAIN-SUFFIX", "DOMAIN-KEYWORD", "IP-CIDR", "IP-CIDR6", "PROCESS-NAME"]
    static let builtins = ["DIRECT", "REJECT"]
    @MainActor static var saved: [Self] = {
        guard let data = UserDefaults.standard.data(forKey: "localRules.v1") else { return [] }
        return (try? JSONDecoder().decode([Self].self, from: data)) ?? []
    }() {
        didSet {
            UserDefaults.standard.set(try? JSONEncoder().encode(saved.filter { !$0.temporary }), forKey: "localRules.v1")
        }
    }

    var valid: Bool {
        guard Self.types.contains(kind), [value, target].allSatisfy({
            !$0.isEmpty && !$0.contains(",") && $0.rangeOfCharacter(from: .controlCharacters) == nil
        }) else { return false }
        if kind.hasPrefix("IP-") {
            let parts = value.components(separatedBy: "/")
            guard parts.count == 2, let prefix = Int(parts[1]), prefix >= 0 else { return false }
            return kind == "IP-CIDR" ? IPv4Address(parts[0]) != nil && prefix <= 32 :
                IPv6Address(parts[0]) != nil && prefix <= 128
        }
        return kind == "PROCESS-NAME" || value.rangeOfCharacter(from: .whitespaces) == nil
    }

    static func merge(_ rules: [Self], profile: String, into yaml: inout Node, layout: RuleLayout = .init()) throws -> Int {
        let active = rules.filter { $0.enabled && ($0.profile == nil || $0.profile == profile) }
        guard !active.isEmpty || layout != RuleLayout() else { return 0 }
        if let old = yaml["rules"], old.sequence == nil && old.null == nil { throw CocoaError(.fileReadCorruptFile) }
        let rows = try layout.rows(rules, profile: profile, yaml: yaml).filter(\.enabled)
        yaml["rules"] = .sequence(.init(rows.map { Node($0.line, .implicit, .doubleQuoted) }))
        return active.count - rows.filter { $0.local != nil }.count
    }
}

@MainActor
struct LocalRuleEditor: View {
    let profile: String
    let original: [LocalRule]
    let close: () -> Void
    @State var rules: [LocalRule]
    @State var draft: LocalRule?
    @State private var targets = LocalRule.builtins
    @State private var busy = false
    @State private var error = ""

    static func open(on window: NSWindow, new: LocalRule? = nil) {
        guard RemoteControlManager.selectConfig == nil else {
            let alert = NSAlert()
            alert.messageText = "请先切换到本地控制器"
            alert.beginSheetModal(for: window)
            return
        }
        let sheet = NSWindow()
        let name = ConfigManager.selectConfigName
        var initial = new
        if !LocalRule.saved.contains(where: { $0.id == initial?.id }) { initial?.profile = name }
        let editor = Self(profile: name, original: LocalRule.saved, close: { [weak window, weak sheet] in
            if let sheet { window?.endSheet(sheet) }
        }, rules: LocalRule.saved, draft: initial)
        sheet.contentViewController = NSHostingController(rootView: editor)
        window.beginSheet(sheet)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("本地规则 · \(profile)").font(.headline)
            if let item = Binding($draft) {
                Form {
                    Picker("匹配类型", selection: item.kind) {
                        ForEach(LocalRule.types, id: \.self) { Text($0) }
                    }
                    TextField("匹配值", text: item.value, prompt: Text("域名、关键词、IP 网段或进程名"))
                    Picker("策略", selection: item.target) {
                        ForEach(targets, id: \.self) { Text($0) }
                    }
                    Picker("范围", selection: Binding(get: {
                        item.wrappedValue.temporary ? 2 : (item.wrappedValue.profile == nil ? 1 : 0)
                    }, set: { index in
                        item.wrappedValue.profile = index == 1 ? nil : profile
                        item.wrappedValue.temporary = index == 2
                    })) {
                        Text("当前订阅").tag(0)
                        Text("所有订阅").tag(1)
                        Text("当前订阅 · 退出应用后失效").tag(2)
                    }
                }.formStyle(.grouped)
                Text("新规则优先匹配。缺少目标策略组的订阅会跳过该规则。").foregroundStyle(.secondary)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red).lineLimit(3) }
            HStack {
                Spacer()
                Button("取消", action: close).keyboardShortcut(.cancelAction)
                Button("保存并应用", action: save).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 630, height: 410).disabled(busy)
        .task {
            let groups = await ApiRequest.requestProxyGroupList().proxyGroups.map(\.name)
            targets += groups.filter { !targets.contains($0) && $0 != "GLOBAL" }.sorted()
        }
    }

    private func save() {
        var next = rules
        if var item = draft {
            item.value = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard item.valid, targets.contains(item.target) else {
                error = "请检查匹配值和策略。IP 需要网段前缀，例如 192.0.2.1/32。"
                return
            }
            if let index = next.firstIndex(where: { $0.id == item.id }) { next[index] = item }
            else { next.insert(item, at: 0) }
        }
        busy = true
        Task {
            defer { busy = false }
            if let message = await ConfigReloadManager.shared.saveRules(next, profile: profile, original: original) {
                error = message
            } else { close() }
        }
    }
}
