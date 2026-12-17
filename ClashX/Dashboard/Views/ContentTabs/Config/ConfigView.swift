//
//  ConfigView.swift
//  ClashX Dashboard
//
//

import SwiftUI

struct ConfigView: View {
	
	@State var httpPort: Int = 0
	@State var socks5Port: Int = 0
	@State var mixedPort: Int = 0
	@State var redirPort: Int = 0
	@State var mode: ClashProxyMode = .direct
	@State var logLevel: ClashLogLevel = .unknow
	@State var allowLAN: Bool = false
	@State var sniffer: Bool = false
	@State var ipv6: Bool = false
	
	@State var enableTUNDevice: Bool = false
	@State var tunIPStack: String = "System"
	@State var deviceName: String = "utun9"
	@State var interfaceName: String = "en0"
	
	@State private var hasLoadedConfig = false
	@State private var isSwitchingMode = false
    @State private var isSettingAllowLAN = false
    @State private var isSettingTUN = false
    @State private var proxyPortDraft: [String: String] = [:]
    @State private var isApplyingProxyPorts = false
    @State private var proxyPortError: String?
	
	private let toggleStyle = SwitchToggleStyle()
	
	var body: some View {
		ScrollView {
			modeView
			
			content1
				.padding()

            if RemoteControlManager.selectConfig == nil {
                applyProxyPortsControls
                    .padding(.horizontal)
            }
			
			Divider()
				.padding()
			
			tunView
				.padding()
			
			Divider()
				.padding()
			
			content2
				.padding()
		}
        .background(Color("SwiftUI Colors/WindowBackgroundColor"))
		.disabled(!hasLoadedConfig)
        .alert("Could not apply proxy ports", isPresented: Binding(
            get: { proxyPortError != nil },
            set: { if !$0 { proxyPortError = nil } }
        )) {
            Button("OK", role: .cancel) { proxyPortError = nil }
        } message: {
            Text(proxyPortError ?? "")
        }
		.task {
			await loadConfig()
		}
	}

	@MainActor
	func loadConfig() async {
		hasLoadedConfig = false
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
		mode = config.mode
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
	
	
	var modeView: some View {
		Picker("", selection: Binding(get: { mode }, set: { requestedMode in
            guard hasLoadedConfig, !isSwitchingMode, requestedMode != mode else { return }
            isSwitchingMode = true
            Task { @MainActor in
                defer { isSwitchingMode = false }
                if await AppDelegate.shared.switchProxyMode(mode: requestedMode) {
                    mode = requestedMode
                }
            }
        })) {
			ForEach([
				ClashProxyMode.direct,
				.rule,
				.global
			], id: \.self) {
				Text($0.name).tag($0)
			}
		}
		.disabled(isSwitchingMode)
		.padding()
		.controlSize(.large)
		.labelsHidden()
		.pickerStyle(.segmented)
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
                .disabled(isSettingTUN)
                .onReceive(ProxyManager.shared.$runtimeTunActive) { newRuntimeTunActive in
                    guard hasLoadedConfig, enableTUNDevice != newRuntimeTunActive else { return }
                    enableTUNDevice = newRuntimeTunActive
                }
			}
			
			
			ConfigItemView(name: "TUN IP Stack") {
//				Picker("", selection: $tunIPStack) {
//					ForEach(["gVisor", "System", "LWIP"], id: \.self) {
//						Text($0)
//					}
//				}
//				.pickerStyle(.menu)
				
				Text(tunIPStack)
					.font(.system(size: 17))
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
			
			ConfigItemView(name: "FakeIP") {
				Button {
                    AppDelegate.shared.flushDNSCache(NSMenuItem())
				} label: {
					Text("Flush dns cache")
				}
			}
		}
	}
}

//struct ConfigView_Previews: PreviewProvider {
//    static var previews: some View {
//        ConfigView()
//    }
//}
