//
//  ProxyConfigHelper.swift
//  com.metacubex.ClashX.ProxyConfigHelper
//
//  Copyright © 2024 west2online. All rights reserved.
//

import Cocoa
import os.log
import Security

class ProxyConfigHelper: NSObject, NSXPCListenerDelegate {
	private typealias RequestHandler = @Sendable (ProxyConfigHelperRequestEnvelope) async throws -> Data

	private struct MessageHandlerStore {
		var handlers: [String: RequestHandler] = [:]

		mutating func register<Message: ProxyConfigHelperXPCMessage>(
			_: Message.Type,
			handler: @Sendable @escaping (Message) async throws -> Message.Response
		) {
			handlers[Message.kind] = { envelope in
				let message = try ProxyConfigHelperXPCCodec.decodeMessage(Message.self, from: envelope)
				let response = try await handler(message)
				return try ProxyConfigHelperXPCCodec.encodeResponse(response, for: Message.self)
			}
		}
	}
	
	private var listener: NSXPCListener
	private var connections = [NSXPCConnection]()
	private var shouldQuitCheckInterval = 2.0
	private var shouldQuit = false
	private lazy var requestHandlers = makeRequestHandlers()
	
	private let metaTask = MetaTask()
	private let metaDNS = MetaDNS()
	
	override init() {
		shouldQuit = false
		listener = NSXPCListener(machServiceName: "com.metacubex.ClashX.ProxyConfigHelper")
		super.init()
		listener.delegate = self
	}
	
	func run() {
		// launchd starts this privileged daemon outside the GUI session. Authenticate
		// peers using the code requirement approved by the administrator at install
		// time, rather than NSRunningApplication's session-specific PID lookup.
		var validatedRequirement: SecRequirement?
		guard let requirement = ProcessInfo.processInfo.environment["CLASHX_HELPER_CLIENT_REQUIREMENT"],
			  !requirement.isEmpty,
			  SecRequirementCreateWithString(requirement as CFString, [], &validatedRequirement) == errSecSuccess else {
			os_log("ProxyConfigHelper missing or invalid installed client code requirement", type: .error)
			return
		}
		listener.setConnectionCodeSigningRequirement(requirement)
		listener.resume()
		os_log("ProxyConfigHelper running with installed client code requirement")
		while !shouldQuit {
			RunLoop.current.run(until: Date(timeIntervalSinceNow: shouldQuitCheckInterval))
		 }
	}
	
	
	// MARK: - NSXPCListenerDelegate
	
	func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
		
		// NSXPCListener rejects peers that do not satisfy the pinned code requirement
		// before calling this delegate.
		
		newConnection.exportedInterface = NSXPCInterface(with: ProxyConfigRemoteProcessProtocol.self)
		newConnection.exportedObject = self
		newConnection.invalidationHandler = {
			guard let index = self.connections.firstIndex(of: newConnection) else { return }
			self.connections.remove(at: index)
			
			if self.connections.isEmpty {
				self.shouldQuit = true
				os_log("ProxyConfigHelper shouldQuit")
			}
		}
		
		connections.append(newConnection)
		os_log("Accepted XPC client pid=%{public}d", type: .info, newConnection.processIdentifier)
		newConnection.resume()
		
		return true
	}
	

	
}

extension ProxyConfigHelper: ProxyConfigRemoteProcessProtocol {
	func sendRequest(_ request: Data, reply: @escaping (Data?, NSString?) -> Void) {
		Task {
			do {
				let response = try await handleRequest(request)
				reply(response, nil)
			} catch {
				let message = error.localizedDescription
				os_log("ProxyConfigHelper request failed: %{public}@", type: .error, message)
				reply(nil, message as NSString)
			}
		}
	}
}

private extension ProxyConfigHelper {
	private func makeRequestHandlers() -> [String: RequestHandler] {
		var store = MessageHandlerStore()

		store.register(ProxyConfigHelperMessages.GetVersion.self) { [unowned self] _ in
            await helperVersion()
		}

		store.register(ProxyConfigHelperMessages.GetUsedPorts.self) { [unowned self] _ in
			await getUsedPorts()
		}

		store.register(ProxyConfigHelperMessages.StartMeta.self) { [unowned self] message in
			await startMeta(message)
		}

		store.register(ProxyConfigHelperMessages.StopMeta.self) { [unowned self] _ in
			try await stopMeta()
			return ProxyConfigHelperExplicitSuccess()
		}

		store.register(ProxyConfigHelperMessages.TerminateExistingMeta.self) { [unowned self] _ in
			return await terminateExistingMeta()
		}

		store.register(ProxyConfigHelperMessages.UpdateTun.self) { [unowned self] message in
			try await updateTun(message)
			return ProxyConfigHelperExplicitSuccess()
		}

		store.register(ProxyConfigHelperMessages.FlushDnsCache.self) { [unowned self] _ in
			await flushDnsCache()
			return ProxyConfigHelperExplicitSuccess()
		}

		store.register(ProxyConfigHelperMessages.EnableProxy.self) { [unowned self] message in
			await enableProxy(message)
		}

		store.register(ProxyConfigHelperMessages.DisableProxy.self) { [unowned self] message in
			await disableProxy(message)
		}

		store.register(ProxyConfigHelperMessages.RestoreProxy.self) { [unowned self] message in
			try await restoreProxy(message)
		}

		store.register(ProxyConfigHelperMessages.RestoreOwnedProxyOnExit.self) { [unowned self] message in
			try await restoreOwnedProxyOnExit(message)
		}

		store.register(ProxyConfigHelperMessages.GetCurrentProxySetting.self) { [unowned self] _ in
			try await currentProxySetting()
		}

		return store.handlers
	}

	func handleRequest(_ data: Data) async throws -> Data {
		let envelope = try ProxyConfigHelperXPCCodec.decodeRequestEnvelope(from: data)
		guard let handler = requestHandlers[envelope.kind] else {
			throw ProxyConfigHelperXPCError.unexpectedMessage(envelope.kind)
		}
		return try await handler(envelope)
	}

    @MainActor
	func helperVersion() -> String {
		Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
	}

	@MainActor
	func enableProxy(_ message: ProxyConfigHelperMessages.EnableProxy) -> String? {
		let tool = ProxySettingTool()
		let changed = tool.enableProxyWithport(Int32(message.port),
		                         socksPort: Int32(message.socksPort),
		                         pacUrl: message.pac ?? "",
		                         filterInterface: message.filterInterface,
		                         ignoreList: message.ignoreList)
		return changed ? nil : "Could not apply system proxy settings."
	}

	@MainActor
	func disableProxy(_ message: ProxyConfigHelperMessages.DisableProxy) -> String? {
		let tool = ProxySettingTool()
		return tool.disableProxyWithfilterInterface(message.filterInterface) ? nil : "Could not disable system proxy settings."
	}

	@MainActor
	func restoreProxy(_ message: ProxyConfigHelperMessages.RestoreProxy) throws -> String? {
		let info = try message.info.dictionary()
		let tool = ProxySettingTool()
		let restored = tool.restoreProxySetting(info,
		                        currentPort: Int32(message.currentPort),
		                        currentSocksPort: Int32(message.socksPort),
		                        filterInterface: message.filterInterface)
		return restored ? nil : "Could not restore system proxy settings."
	}

	@MainActor
	func restoreOwnedProxyOnExit(_ message: ProxyConfigHelperMessages.RestoreOwnedProxyOnExit) throws -> String? {
		guard (0...65535).contains(message.currentPort),
		      (0...65535).contains(message.socksPort),
		      message.currentPort > 0 || message.socksPort > 0 else { return "Invalid proxy ports." }
		let info = try message.info.dictionary()
		let restored = ProxySettingTool().restoreOwnedProxy(onExit: info,
		                        port: Int32(message.currentPort),
		                        socksPort: Int32(message.socksPort),
		                        filterInterface: message.filterInterface,
		                        ignoreList: message.ignoreList)
		return restored ? nil : "Could not restore system proxy settings on exit."
	}

	@MainActor
	func currentProxySetting() throws -> ProxyConfigHelperPropertyList {
		let info = ProxySettingTool.currentProxySettings() as? [String: Any] ?? [:]
		return try ProxyConfigHelperPropertyList(info)
	}

	@MainActor
    func startMeta(_ message: ProxyConfigHelperMessages.StartMeta) async -> String? {
        await metaTask.start(message.path,
                             confPath: message.confPath,
                             confFilePath: message.confFilePath,
                             confJSON: message.confJSON)
    }

	@MainActor
	func stopMeta() async throws {
		try await metaTask.stop()
	}

	@MainActor
	func terminateExistingMeta() async -> Bool {
		return await metaTask.terminateExistingMeta()
	}

	@MainActor
	func getUsedPorts() async -> String? {
		await metaTask.getUsedPorts()
	}

	@MainActor
	func updateTun(_ message: ProxyConfigHelperMessages.UpdateTun) async throws {
		metaDNS.setCustomDNS(message.dns)
		let applied = try message.state ? metaDNS.hijackDNS() : metaDNS.revertDNS()
		if applied {
			await metaDNS.flushDnsCache()
		}
	}

	@MainActor
	func flushDnsCache() async {
		await metaDNS.flushDnsCache()
	}
}
