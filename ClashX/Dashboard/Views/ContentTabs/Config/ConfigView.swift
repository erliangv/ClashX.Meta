//
//  ConfigView.swift
//  ClashX Dashboard
//
//

import SwiftUI

struct ConfigView: View {
    let segment: ConfigContentSegment
	
	@State var httpPort: Int = 0
	@State var socks5Port: Int = 0
	@State var mixedPort: Int = 0
	@State var redirPort: Int = 0
	@EnvironmentObject var toolbarState: DashboardToolbarState
	@State var logLevel: ClashLogLevel = .unknow
	@State var allowLAN: Bool = false
	@State var sniffer: Bool = false
	@State var ipv6: Bool = false
	
	@State var enableTUNDevice: Bool = false
	@State var tunIPStack: String = "System"
	@State var deviceName: String = "utun9"
	@State var interfaceName: String = "en0"
	
	@State private var hasLoadedConfig = false
    @State private var isSettingAllowLAN = false
    @State private var isSettingTUN = false
    @State private var isSettingTunStack = false
    @State private var tunStackError: String?
    @State private var proxyPortDraft: [String: String] = [:]
    @State private var isApplyingProxyPorts = false
    @State private var proxyPortError: String?
    @AppStorage(Settings.autoNetworkRecoveryKey) private var autoNetworkRecovery = true
	
	private let toggleStyle = SwitchToggleStyle()
	
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                DashboardProfileManagementView(segment: segment)
                if segment == .core {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Core Configuration").font(.title3.weight(.semibold))
                        content1.disabled(!hasLoadedConfig)
                        if RemoteControlManager.selectConfig == nil {
                            applyProxyPortsControls.disabled(!hasLoadedConfig)
                        }
                        Text("TUN").font(.headline).padding(.top, 4)
                        tunView.disabled(!hasLoadedConfig)
                        Text("Network").font(.headline).padding(.top, 4)
                        content2
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: 1100, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(DashboardTheme.pageBackground)
        .alert("Could not apply proxy ports", isPresented: Binding(
            get: { proxyPortError != nil },
            set: { if !$0 { proxyPortError = nil } }
        )) {
            Button("OK", role: .cancel) { proxyPortError = nil }
        } message: {
            Text(proxyPortError ?? "")
        }
        .alert("Could not change TUN stack", isPresented: Binding(
            get: { tunStackError != nil },
            set: { if !$0 { tunStackError = nil } }
        )) {
            Button("OK", role: .cancel) { tunStackError = nil }
        } message: {
            Text(tunStackError ?? "")
        }
        .task(id: segment) { if segment == .core { await loadConfig() } }
        .onReceive(NotificationCenter.default.publisher(for: .reloadDashboard)) { _ in
            if segment == .core { Task { await loadConfig() } }
        }
    }

	@MainActor
	func loadConfig() async {
		hasLoadedConfig = false
		toolbarState.configMode = nil
		guard let config = await ApiRequest.requestConfig(), !Task.isCancelled else { return }
		apply(config: config)
	}

	@MainActor
	func refreshConfig() async {
		guard let config = await ApiRequest.requestConfig(), !Task.isCancelled else { return }
		apply(config: config)
	}

	@MainActor
	func apply(config: ClashConfig) {
        let oldPorts = runningProxyPorts
        if proxyPortDraft.isEmpty || proxyPortDraft == oldPorts.parameters.mapValues(String.init) ||
            RemoteControlManager.selectConfig != nil {
            proxyPortDraft = ProxyListenerPorts(config).parameters.mapValues(String.init)
        }
		httpPort = config.port
		socks5Port = config.socksPort
		mixedPort = config.mixedPort
		redirPort = config.redirPort
		toolbarState.configMode = config.mode
		logLevel = config.logLevel

		allowLAN = config.allowLan
		sniffer = config.sniffing
		ipv6 = config.ipv6

		enableTUNDevice = config.tun.enable
		tunIPStack = config.tun.stack
		deviceName = config.tun.device
		interfaceName = config.interfaceName

		hasLoadedConfig = true
	}
	
	
    private var runningProxyPorts: ProxyListenerPorts {
        ProxyListenerPorts(http: httpPort, socks5: socks5Port, mixed: mixedPort, redir: redirPort)
    }

    private var requestedProxyPorts: ProxyListenerPorts? {
        guard let http = Settings.parseProxyPort(proxyPortDraft["port"] ?? ""),
              let socks5 = Settings.parseProxyPort(proxyPortDraft["socks-port"] ?? ""),
              let mixed = Settings.parseProxyPort(proxyPortDraft["mixed-port"] ?? ""),
              let redir = Settings.parseProxyPort(proxyPortDraft["redir-port"] ?? "") else { return nil }
        let ports = ProxyListenerPorts(http: http, socks5: socks5, mixed: mixed, redir: redir)
        return ports.isValid ? ports : nil
    }

    private var applyProxyPortsControls: some View {
        HStack {
            Text(requestedProxyPorts == nil
                 ? LocalizedStringKey("Enter distinct ports from 0 to 65535. Zero disables a listener.")
                 : LocalizedStringKey("0 disables a listener. Applying may interrupt connections using changed ports."))
                .font(.caption)
                .foregroundStyle(requestedProxyPorts == nil ? Color.red : Color.secondary)
                .help("Redirect listener support depends on the operating system.")
            Spacer()
            if isApplyingProxyPorts { ProgressView().controlSize(.small) }
            Button("Apply Ports", action: applyProxyPorts)
                .disabled(isApplyingProxyPorts || requestedProxyPorts == nil ||
                          requestedProxyPorts == runningProxyPorts)
        }
    }

    private func applyProxyPorts() {
        guard hasLoadedConfig, !isApplyingProxyPorts, RemoteControlManager.selectConfig == nil,
              let ports = requestedProxyPorts, ports != runningProxyPorts else { return }
        isApplyingProxyPorts = true
        Task { @MainActor in
            defer { isApplyingProxyPorts = false }
            let failure = await ConfigReloadManager.shared.setProxyListenerPorts(ports)
            await refreshConfig()
            if let failure {
                proxyPortError = failure
            } else {
                proxyPortDraft = ports.parameters.mapValues(String.init)
            }
        }
    }

    private func proxyPortItem(_ title: LocalizedStringKey, key: String, value: Int) -> some View {
        ConfigItemView(name: title) {
            if RemoteControlManager.selectConfig == nil {
                TextField(title, text: Binding(
                    get: { proxyPortDraft[key] ?? String(value) },
                    set: { proxyPortDraft[key] = $0 }
                ))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .onSubmit(applyProxyPorts)
                .disabled(isApplyingProxyPorts)
            } else {
                Text(String(value)).font(.system(size: 17))
            }
        }
    }

	var content1: some View {
		LazyVGrid(columns: [
			GridItem(.flexible()),
			GridItem(.flexible())
		], alignment: .leading) {
            proxyPortItem("Http Port", key: "port", value: httpPort)
            proxyPortItem("Socks5 Port", key: "socks-port", value: socks5Port)
            proxyPortItem("Mixed Port", key: "mixed-port", value: mixedPort)
            proxyPortItem("Redir Port", key: "redir-port", value: redirPort)
			
			ConfigItemView(name: "Log Level") {
				Text(logLevel.rawValue.capitalized)
					.font(.system(size: 17))
				
//				Picker("", selection: $logLevel) {
//					ForEach([
//						ClashLogLevel.silent,
//						.error,
//						.warning,
//						.info,
//						.debug,
//						.unknow
//					], id: \.self) {
//						Text($0.rawValue.capitalized).tag($0)
//					}
//				}
//				.disabled(true)
//				.pickerStyle(.menu)
			}
			
			ConfigItemView(name: "ipv6") {
				Toggle("", isOn: $ipv6)
					.toggleStyle(toggleStyle)
					.disabled(true)
			}
		}
	}
	
		var tunView: some View {
		LazyVGrid(columns: [
			GridItem(.flexible()),
			GridItem(.flexible())
		], alignment: .leading) {
			
			
			ConfigItemView(name: "Enable TUN Device") {
                Toggle("", isOn: userToggle($enableTUNDevice) { newValue in
                    guard newValue != ProxyManager.shared.runtimeState.tunActive else { return }
                    Task { await ProxyManager.shared.setTunEnabled(newValue) }
                })
                .toggleStyle(toggleStyle)
                .onReceive(ProxyManager.shared.$isApplyingUserTunChange) { isPending in
                    isSettingTUN = isPending
                }
                .disabled(isSettingTUN || isSettingTunStack)
                .onReceive(ProxyManager.shared.$runtimeTunActive) { newRuntimeTunActive in
                    guard hasLoadedConfig, enableTUNDevice != newRuntimeTunActive else { return }
                    enableTUNDevice = newRuntimeTunActive
                }
			}
			
			
            ConfigItemView(name: "TUN IP Stack") {
                Picker("TUN IP Stack", selection: Binding(
                    get: { tunIPStack.lowercased() },
                    set: { value in
                        guard let stack = ClashTunStack(rawValue: value),
                              value != tunIPStack.lowercased(),
                              !isSettingTunStack, !isSettingTUN else { return }
                        isSettingTunStack = true
                        Task { @MainActor in
                            defer { isSettingTunStack = false }
                            let failure = await ConfigReloadManager.shared.setTunStack(stack)
                            await refreshConfig()
                            tunStackError = failure
                        }
                    }
                )) {
                    ForEach(ClashTunStack.allCases, id: \.rawValue) { stack in
                        Text(stack.title).tag(stack.rawValue)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .disabled(isSettingTUN || isSettingTunStack || RemoteControlManager.selectConfig != nil)
                .help("Changing the TUN stack may briefly interrupt connections.")
            }

			ConfigItemView(name: "Device Name") {
				Text(deviceName)
					.font(.system(size: 17))
			}
			
			
			ConfigItemView(name: "Interface Name") {
				Text(interfaceName)
					.font(.system(size: 17))
			}
			
		}
	}
	
    // Updating @State from a kernel snapshot is display-only. Only a control
    // writing through this binding may change an override or send a request.
    private func userToggle(_ state: Binding<Bool>, onChange: @escaping (Bool) -> Void) -> Binding<Bool> {
        Binding(get: { state.wrappedValue }, set: { newValue in
            guard hasLoadedConfig, state.wrappedValue != newValue else { return }
            state.wrappedValue = newValue
            onChange(newValue)
        })
    }

	var content2: some View {
		LazyVGrid(columns: [
			GridItem(.flexible()),
			GridItem(.flexible())
		], alignment: .leading) {
			
			ConfigItemView(name: "Allow LAN proxy connections") {
                Toggle("", isOn: Binding(get: { allowLAN }, set: { newValue in
                    guard hasLoadedConfig, allowLAN != newValue, !isSettingAllowLAN else { return }
                    isSettingAllowLAN = true
                    Task { @MainActor in
                        defer { isSettingAllowLAN = false }
                        if await ConfigReloadManager.shared.setAllowLan(newValue) {
                            allowLAN = newValue
                        }
                        await refreshConfig()
                    }
                }))
                .toggleStyle(toggleStyle)
                .disabled(isSettingAllowLAN)
			}
            .disabled(!hasLoadedConfig)
            .help("Allows devices on your LAN to connect to the proxy. It does not enable IP forwarding or make this Mac a transparent gateway.")
			
			ConfigItemView(name: "Sniffer") {
                Toggle("", isOn: userToggle($sniffer) { newValue in
                    ConfigOverride.shared.snifferEnable = newValue
                    Task {
                        await ApiRequest.updateSniffing(enable: newValue)
                        await refreshConfig()
                    }
                })
                .toggleStyle(toggleStyle)
			}
            .disabled(!hasLoadedConfig)
			
			/*
			ConfigItemView(name: "Reload") {
				Button {
					Task {
						await ConfigReloadManager.shared.updateConfig()
					}
				} label: {
					Text("Reload config file")
				}
			}
			 */
			
			ConfigItemView(name: "GEO Databases") {
				Button {
					Task {
						_ = await ApiRequest.updateGEO()
					}
				} label: {
					Text("Update GEO Databases")
				}
			}
            .disabled(!hasLoadedConfig)
			
			ConfigItemView(name: "FakeIP") {
				Button {
                    AppDelegate.shared.flushDNSCache(NSMenuItem())
				} label: {
					Text("Flush dns cache")
				}
			}
            .disabled(!hasLoadedConfig)

            if RemoteControlManager.selectConfig == nil {
                ConfigItemView(name: "Automatic Network Recovery") {
                    Toggle("", isOn: $autoNetworkRecovery)
                        .toggleStyle(toggleStyle)
                        .onChange(of: autoNetworkRecovery) { enabled in
                            AppDelegate.shared.networkRecoveryPreferenceChanged(enabled: enabled)
                        }
                }
                .help("Check and recover the local core, system proxy and TUN after waking or changing networks.")
            }
		}
	}
}

//struct ConfigView_Previews: PreviewProvider {
//    static var previews: some View {
//        ConfigView()
//    }
//}

// MARK: - Profile management

extension Notification.Name {
    static let dashboardSubscriptionsChanged = Notification.Name("dashboardSubscriptionsChanged")
    static let dashboardControllersChanged = Notification.Name("dashboardControllersChanged")
    static let dashboardSubscriptionImport = Notification.Name("dashboardSubscriptionImport")
}

@MainActor
final class DashboardSubscriptionImportQueue {
    static let shared = DashboardSubscriptionImportQueue()
    struct Import {
        let url: String
        let name: String?
    }
    private var imports: [Import] = []
    var hasPending: Bool { !imports.isEmpty }
    func enqueue(url: String, name: String?) {
        imports.append(.init(url: url, name: name))
        NotificationCenter.default.post(name: .dashboardSubscriptionImport, object: nil)
    }
    func next() -> Import? {
        imports.isEmpty ? nil : imports.removeFirst()
    }
}

private struct DashboardSubscriptionDraft: Identifiable {
    var id = UUID()
    var name = ""
    var url = ""
    var ageKey = ""
    var userAgent = ""
    var editing: RemoteConfigModel?
    var fromImport = false
    var fallbackName: String { URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines))?.host ?? "" }
    var resolvedName: String {
        editing?.name ?? (name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          ? fallbackName : name.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    var valid: Bool {
        guard let parsed = URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parsed.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parsed.host, !host.isEmpty else { return false }
        let value = resolvedName
        return !value.isEmpty && value != "." && value != ".." &&
            !value.contains("/") && !value.contains("\\") &&
            value.rangeOfCharacter(from: .controlCharacters) == nil &&
            (ageKey.isEmpty || ageKey.uppercased().hasPrefix("AGE-SECRET-KEY"))
    }
}

private struct DashboardControllerDraft: Identifiable {
    var id = UUID()
    var name = ""
    var url = ""
    var secret = ""
    var valid: Bool {
        guard let parsed = URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parsed.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parsed.host, !host.isEmpty else { return false }
        return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

@MainActor
private struct DashboardProfileManagementView: View {
    let segment: ConfigContentSegment
    @State private var localNames: [String] = []
    @State private var revision = 0
    @State private var intervalHours = Int(Settings.configAutoUpdateInterval / 3600)
    @State private var subscriptionDraft: DashboardSubscriptionDraft?
    @State private var controllerDraft: DashboardControllerDraft?
    @State private var deleteSubscription: RemoteConfigModel?
    @State private var deleteController: RemoteControl?
    @State private var error: String?
    @State private var switching = false
    @State private var updatingAll = false
    @State private var visible = false

    private var subscriptions: [RemoteConfigModel] { RemoteConfigManager.shared.configs }
    private var profiles: [String] { sortedProfiles(Set(localNames).union(subscriptions.map(\.name))) }
    private var localProfiles: [String] { sortedProfiles(Set(localNames).subtracting(subscriptions.map(\.name))) }
    private var remoteProfiles: [String] { sortedProfiles(Set(subscriptions.map(\.name))) }

    private func sortedProfiles(_ names: Set<String>) -> [String] {
        let selected = ConfigManager.selectConfigName
        return names.sorted {
            if ($0 == selected) != ($1 == selected) { return $0 == selected }
            return $0.localizedStandardCompare($1) == .orderedAscending
        }
    }

    var body: some View {
        let _ = revision
        VStack(alignment: .leading, spacing: 18) {
            switch segment {
            case .profiles:
                localProfileSection
                remoteProfileSection
                subscriptionSettings
            case .core:
                connectionPolicy
            case .controllers:
                controllers
            }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .task {
            await reloadLocalProfiles()
            showPendingImport()
        }
        .onReceive(NotificationCenter.default.publisher(for: .dashboardSubscriptionsChanged)) { _ in
            refresh()
            Task { await reloadLocalProfiles() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .dashboardControllersChanged)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .reloadDashboard)) { _ in
            refresh()
            Task { await reloadLocalProfiles() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .dashboardSubscriptionImport)) { _ in showPendingImport() }
        .onChange(of: segment) { newValue in
            if newValue == .profiles { showPendingImport() }
        }
        .sheet(item: $subscriptionDraft, onDismiss: { showPendingImport() }) { draft in
            DashboardSubscriptionEditor(draft: draft, takenNames: Set(profiles), onSave: saveSubscription)
        }
        .sheet(item: $controllerDraft, onDismiss: { showPendingImport() }) { draft in
            DashboardControllerEditor(draft: draft) { newValue in
                RemoteControlManager.configs.append(RemoteControl(
                    name: newValue.name.trimmingCharacters(in: .whitespacesAndNewlines),
                    url: newValue.url.trimmingCharacters(in: .whitespacesAndNewlines),
                    secret: newValue.secret
                ))
                refresh()
            }
        }
        .alert("Remove subscription?", isPresented: Binding(
            get: { deleteSubscription != nil }, set: { if !$0 { deleteSubscription = nil } }
        ), presenting: deleteSubscription) { model in
            Button("Cancel", role: .cancel) { deleteSubscription = nil }
            Button("Remove", role: .destructive) {
                guard !model.updating else { return }
                RemoteConfigManager.shared.configs.removeAll { $0 === model }
                RemoteConfigManager.shared.saveConfigs()
                deleteSubscription = nil
                refresh()
            }
        } message: { model in
            Text(model.name)
            Text("The downloaded configuration file is kept.")
        }
        .alert("Remove remote controller?", isPresented: Binding(
            get: { deleteController != nil }, set: { if !$0 { deleteController = nil } }
        ), presenting: deleteController) { model in
            Button("Cancel", role: .cancel) { deleteController = nil }
            Button("Remove", role: .destructive) {
                if RemoteControlManager.selectConfig?.uuid == model.uuid { RemoteControlManager.select(nil) }
                RemoteControlManager.configs.removeAll { $0.uuid == model.uuid }
                deleteController = nil
                refresh()
            }
        } message: { model in Text(model.name) }
        .alert("Update failed", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
    }

    private var localProfileSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                sectionTitle("Local Profiles", count: localProfiles.count)
                Spacer()
                Button {
                    Task { await ConfigFileManager.shared.openConfigFolder() }
                } label: { Label("Open config folder", systemImage: "folder") }
            }
            profileGrid(localProfiles, emptyTitle: "No local profiles")
        }
    }

    private var remoteProfileSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                sectionTitle("Remote Subscriptions", count: remoteProfiles.count)
                Spacer()
                Button {
                    updatingAll = true
                    Task { @MainActor in
                        defer { updatingAll = false; refresh() }
                        await RemoteConfigManager.shared.updateCheck(ignoreTimeLimit: true, showNotification: true)
                    }
                } label: { Label("Update Subscriptions", systemImage: "arrow.clockwise") }
                .disabled(updatingAll || subscriptions.isEmpty)
                Button { subscriptionDraft = DashboardSubscriptionDraft() } label: {
                    Label("Add Subscription", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            }
            profileGrid(remoteProfiles, emptyTitle: "No remote subscriptions")
        }
    }

    private func sectionTitle(_ title: LocalizedStringKey, count: Int) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.headline)
            Text(String(count)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(Color.primary.opacity(0.06), in: Capsule())
        }
    }

    @ViewBuilder
    private func profileGrid(_ names: [String], emptyTitle: LocalizedStringKey) -> some View {
        if names.isEmpty {
            Text(emptyTitle)
                .font(.subheadline).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(cardBackground())
        } else {
            DashboardProfileCardGrid(minimumWidth: 250, spacing: 10) {
                ForEach(names, id: \.self) { name in
                    profileCard(name: name, subscription: subscriptions.first { $0.name == name })
                }
            }
        }
    }

    private func refresh() { revision &+= 1 }

    private func reloadLocalProfiles() async {
        let usesCloud = ICloudManager.shared.useICloudRelay.value
        let names = usesCloud ? await ICloudManager.shared.getConfigFilesList() : ConfigManager.getConfigFilesList()
        guard !Task.isCancelled, usesCloud == ICloudManager.shared.useICloudRelay.value else { return }
        localNames = names
        refresh()
    }

    private func showPendingImport() {
        guard visible, segment == .profiles, subscriptionDraft == nil, controllerDraft == nil,
              let next = DashboardSubscriptionImportQueue.shared.next() else { return }
        subscriptionDraft = DashboardSubscriptionDraft(name: next.name ?? "", url: next.url, fromImport: true)
    }

    private func cardBackground(active: Bool = false) -> some View {
        RoundedRectangle(cornerRadius: 12)
            .fill(Color(nsColor: .windowBackgroundColor))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(active ? Color.blue : DashboardTheme.cardBorder, lineWidth: active ? 1.6 : 1)
            }
    }

    private func profileCard(name: String, subscription: RemoteConfigModel?) -> some View {
        let active = RemoteControlManager.selectConfig == nil && ConfigManager.selectConfigName == name
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: subscription == nil ? "doc.text" : "antenna.radiowaves.left.and.right")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(active ? Color.blue : Color.secondary)
                    .frame(width: 26, height: 26)
                    .background((active ? Color.blue : Color.secondary).opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.system(size: 14, weight: .semibold)).lineLimit(1).help(name)
                    if let subscription, let host = URL(string: subscription.url)?.host {
                        Text(host).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    } else {
                        Text("Local Profile").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 2)
                if let subscription {
                    Menu {
                        Button("Update") { updateSubscription(subscription, activate: false) }
                            .disabled(subscription.updating)
                        Button("Edit") {
                            subscriptionDraft = DashboardSubscriptionDraft(
                                name: subscription.name, url: subscription.url,
                                ageKey: subscription.ageSecretKey ?? "", userAgent: subscription.userAgent ?? "",
                                editing: subscription)
                        }
                        .disabled(subscription.updating)
                        Divider()
                        Button("Remove", role: .destructive) { deleteSubscription = subscription }
                            .disabled(subscription.updating)
                    } label: { Image(systemName: "ellipsis.circle").font(.system(size: 16)) }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("Subscription actions")
                }
            }
            if let usage = subscription?.subscriptionUsage {
                VStack(alignment: .leading, spacing: 4) {
                    if let used = usage.used {
                        HStack(spacing: 8) {
                            if let total = usage.total, total > 0 {
                                let ratio = min(1, Double(used) / Double(total))
                                GeometryReader { geometry in
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(DashboardTheme.usageBarTrack)
                                        Capsule().fill(Color.blue)
                                            .frame(width: geometry.size.width * ratio)
                                    }
                                }
                                .frame(minWidth: 24)
                                .frame(height: 4)
                                .accessibilityLabel("Used Traffic")
                                .accessibilityValue("\(Int(ratio * 100))%")
                            } else {
                                Text("Used Traffic").foregroundStyle(.secondary)
                                Spacer(minLength: 0)
                            }
                            let usedGB = (Double(used) / 1_073_741_824).formatted(.number.precision(.fractionLength(0...2))) + " GB"
                            let totalGB = usage.total.map {
                                (Double($0) / 1_073_741_824).formatted(.number.precision(.fractionLength(0...2))) + " GB"
                            }
                            Text(totalGB.map { "\(usedGB) / \($0)" } ?? usedGB)
                                .monospacedDigit()
                                .fontWeight(.medium)
                                .fixedSize(horizontal: true, vertical: false)
                                .help("Used Traffic")
                        }
                        .font(.caption)
                    }
                    if let expire = usage.expire {
                        let formatter: DateFormatter = {
                            let value = DateFormatter()
                            value.dateFormat = "yyyy-MM-dd HH:mm"
                            return value
                        }()
                        Text("Expiration: \(formatter.string(from: Date(timeIntervalSince1970: Double(expire))))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
            Divider()
            HStack(spacing: 8) {
                if let subscription {
                    if subscription.updating {
                        ProgressView().controlSize(.small)
                        Text("Updating").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Last updated: \(subscription.displayingTimeString())").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                if active {
                    Label("In Use", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.blue)
                } else {
                    Button("Use Profile") {
                        switching = true
                        Task { @MainActor in
                            defer { switching = false; refresh() }
                            await ConfigReloadManager.shared.updateConfig(configName: name)
                        }
                    }
                    .disabled(switching || !localNames.contains(name) || RemoteControlManager.selectConfig != nil)
                    .controlSize(.small)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(10)
        .background(cardBackground(active: active))
    }

    private var subscriptionSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Subscription Settings").font(.headline)
            HStack {
                Text("Automatically Update Subscriptions")
                Spacer()
                Toggle("Automatically Update Subscriptions", isOn: Binding(
                    get: { RemoteConfigManager.autoUpdateEnable },
                    set: { RemoteConfigManager.autoUpdateEnable = $0; refresh() }
                )).labelsHidden()
            }
            HStack {
                Text("Update Interval")
                Spacer()
                TextField("Hours", value: $intervalHours, format: .number)
                    .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 70)
                Text("hours").foregroundStyle(.secondary)
                Button("Apply") {
                    guard intervalHours > 0 else { return }
                    Settings.configAutoUpdateInterval = Double(intervalHours) * 3600
                    RemoteConfigManager.shared.autoUpdateCheck()
                    refresh()
                }
                .disabled(intervalHours <= 0 || Double(intervalHours) * 3600 == Settings.configAutoUpdateInterval)
            }
        }
        .toggleStyle(.switch)
        .padding(12)
        .background(cardBackground())
    }

    private var connectionPolicy: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("Keep Connections on Proxy or Profile Changes").font(.headline)
                Text("Existing connections can keep their original route. A core restart can still disconnect them.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("Keep Connections on Proxy or Profile Changes", isOn: Binding(
                get: { ConnectionManager.keepConnectionsOnRoutingChanges },
                set: { ConnectionManager.keepConnectionsOnRoutingChanges = $0; refresh() }
            )).labelsHidden()
        }
        .toggleStyle(.switch)
        .padding(12)
        .background(cardBackground())
    }

    private var controllers: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Remote Controllers").font(.headline)
                Spacer()
                Button { controllerDraft = DashboardControllerDraft() } label: {
                    Label("Add Controller", systemImage: "plus")
                }
            }
            Picker("Controller", selection: Binding(
                get: { RemoteControlManager.selectConfig?.uuid ?? "" },
                set: { id in RemoteControlManager.select(RemoteControlManager.configs.first { $0.uuid == id }); refresh() }
            )) {
                Text("Local Controller").tag("")
                ForEach(RemoteControlManager.configs, id: \.uuid) { controller in
                    Text(controller.name).tag(controller.uuid)
                }
            }
            ForEach(RemoteControlManager.configs, id: \.uuid) { controller in
                Divider()
                HStack(spacing: 10) {
                    Image(systemName: "server.rack").foregroundStyle(.secondary)
                    VStack(alignment: .leading) {
                        Text(controller.name).fontWeight(.medium)
                        if let host = URL(string: controller.url)?.host {
                            Text(host).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if RemoteControlManager.selectConfig?.uuid == controller.uuid {
                        Label("In Use", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(Color.blue)
                    }
                    Button { deleteController = controller } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).accessibilityLabel("Remove")
                }
            }
        }
        .padding(16)
        .background(cardBackground())
    }

    private func saveSubscription(_ draft: DashboardSubscriptionDraft) {
        let name = draft.resolvedName
        let url = draft.url.trimmingCharacters(in: .whitespacesAndNewlines)
        let age = draft.ageKey.isEmpty ? nil : draft.ageKey
        let ua = draft.userAgent.trimmingCharacters(in: .whitespacesAndNewlines)
        let userAgent = ua.isEmpty ? nil : ua
        let existing = draft.editing ?? (draft.fromImport ? subscriptions.first { $0.name == name } : nil)
        if let existing {
            guard !existing.updating else { return }
            if existing.url != url { existing.subscriptionUsage = nil }
            existing.url = url
            existing.ageSecretKey = age
            existing.userAgent = userAgent
            RemoteConfigManager.shared.saveConfigs()
            updateSubscription(existing, activate: draft.fromImport)
        } else {
            // Local file names and existing subscriptions share the same namespace.
            guard !profiles.contains(name) else {
                error = NSLocalizedString("The remote config name is duplicated", comment: "")
                return
            }
            let model = RemoteConfigModel(url: url, name: name, ageSecretKey: age, userAgent: userAgent)
            model.isPlaceHolderName = draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            RemoteConfigManager.shared.configs.append(model)
            RemoteConfigManager.shared.saveConfigs()
            updateSubscription(model, activate: true)
        }
    }

    private func updateSubscription(_ model: RemoteConfigModel, activate: Bool) {
        guard !model.updating else { return }
        model.updating = true
        refresh()
        Task { @MainActor in
            let failure = await RemoteConfigManager.updateConfig(config: model)
            model.updating = false
            guard RemoteConfigManager.shared.configs.contains(where: { $0 === model }) else { return }
            if let failure {
                error = failure
            } else {
                model.updateTime = Date()
                RemoteConfigManager.shared.saveConfigs()
                if RemoteControlManager.selectConfig == nil {
                    if activate && visible && segment == .profiles {
                        await ConfigReloadManager.shared.updateConfig(configName: model.name)
                    } else if ConfigManager.selectConfigName == model.name {
                        await ConfigReloadManager.shared.updateConfig(onlyIfSelected: model.name)
                    }
                }
            }
            await reloadLocalProfiles()
        }
    }
}

// Measure the actual tallest card in each group at its adaptive column width.
// Cards remain aligned without reserving rows for absent usage/expiry fields.
private struct DashboardProfileCardGrid: Layout {
    let minimumWidth: CGFloat
    let spacing: CGFloat

    private func metrics(width: CGFloat, subviews: Subviews) -> (columns: Int, columnWidth: CGFloat, height: CGFloat) {
        let columns = max(1, Int((width + spacing) / (minimumWidth + spacing)))
        let columnWidth = max(0, (width - CGFloat(columns - 1) * spacing) / CGFloat(columns))
        let height = subviews.map { $0.sizeThatFits(ProposedViewSize(width: columnWidth, height: nil)).height }.max() ?? 0
        return (columns, columnWidth, height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? max(0, $0) : nil } ?? minimumWidth
        let layout = metrics(width: width, subviews: subviews)
        let rows = (subviews.count + layout.columns - 1) / layout.columns
        let height = rows > 0 ? CGFloat(rows) * layout.height + CGFloat(rows - 1) * spacing : 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = metrics(width: bounds.width, subviews: subviews)
        for (index, subview) in subviews.enumerated() {
            let column = index % layout.columns
            let row = index / layout.columns
            subview.place(at: CGPoint(
                x: bounds.minX + CGFloat(column) * (layout.columnWidth + spacing),
                y: bounds.minY + CGFloat(row) * (layout.height + spacing)
            ), anchor: .topLeading, proposal: ProposedViewSize(width: layout.columnWidth, height: layout.height))
        }
    }
}

// MARK: - Dashboard sheets

private struct DashboardSubscriptionEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: DashboardSubscriptionDraft
    let takenNames: Set<String>
    let onSave: (DashboardSubscriptionDraft) -> Void
    @State private var showAdvanced = false
    @State private var validation: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 22, weight: .medium)).foregroundStyle(Color.blue)
                    .frame(width: 44, height: 44)
                    .background(Color.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 4) {
                    Text(LocalizedStringKey(draft.editing == nil ? "Add Subscription" : "Edit Subscription"))
                        .font(.title2.weight(.semibold))
                    Text("Enter a subscription URL to download your profile.")
                        .foregroundStyle(.secondary).font(.subheadline)
                }
            }
            Divider()
            field("Profile Name") {
                TextField(draft.fallbackName.isEmpty ? NSLocalizedString("Optional – generated from URL", comment: "") : draft.fallbackName, text: $draft.name)
                    .disabled(draft.editing != nil)
            }
            field("Subscription URL") {
                TextField("https://…", text: $draft.url)
            }
            DisclosureGroup("Advanced Options", isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 12) {
                    field("Age Secret Key") { SecureField("AGE-SECRET-KEY…", text: $draft.ageKey) }
                    field("User Agent") { TextField("Default", text: $draft.userAgent) }
                }
                .padding(.top, 12)
            }
            if let validation {
                Label(validation, systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.red).font(.caption)
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(LocalizedStringKey(draft.editing == nil ? "Add Subscription" : "Save")) {
                    guard draft.valid else { return }
                    let existing = RemoteConfigManager.shared.configs.first { $0.name == draft.resolvedName }
                    if draft.editing == nil && takenNames.contains(draft.resolvedName) &&
                        !(draft.fromImport && existing != nil && existing?.updating == false) {
                        validation = NSLocalizedString("The remote config name is duplicated", comment: "")
                        return
                    }
                    if let model = draft.editing, model.updating {
                        validation = NSLocalizedString("This subscription is updating. Wait for it to finish before editing it.", comment: "")
                        return
                    }
                    onSave(draft)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!draft.valid)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(24)
        .frame(width: 470)
        .onAppear { showAdvanced = !draft.ageKey.isEmpty || !draft.userAgent.isEmpty }
    }

    private func field<Content: View>(_ label: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(label).font(.subheadline.weight(.medium))
            content().controlSize(.large)
        }
    }
}

private struct DashboardControllerEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: DashboardControllerDraft
    let onSave: (DashboardControllerDraft) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Add Controller", systemImage: "server.rack").font(.title2.weight(.semibold))
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("Profile Name").font(.subheadline.weight(.medium))
                TextField("Profile Name", text: $draft.name)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Controller URL").font(.subheadline.weight(.medium))
                TextField("http://…", text: $draft.url)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Secret").font(.subheadline.weight(.medium))
                SecureField("Secret", text: $draft.secret)
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add Controller") { onSave(draft); dismiss() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(!draft.valid)
            }
        }
        .textFieldStyle(.roundedBorder).controlSize(.large)
        .padding(24).frame(width: 410)
    }
}
