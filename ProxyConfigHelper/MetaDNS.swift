//
//  MetaDNS.swift
//  ClashX



import Cocoa
import SystemConfiguration

// https://github.com/zhuhaow/Specht2/blob/main/app/me.zhuhaow.Specht2.proxy-helper/ProxyHelper.swift

class MetaDNS: NSObject {
	private var customDNS = "8.8.8.8"

	static let savedDNSKey = "ProxyConfigHelper.SavedSystemDNSs"
    var savedDNS = [String: [String]]()
    private let authRef: AuthorizationRef?

    override init() {
        var auth: AuthorizationRef?
        let authFlags: AuthorizationFlags = [.extendRights, .interactionAllowed, .preAuthorize]

        let authErr = AuthorizationCreate(nil, nil, authFlags, &auth)

        if authErr != noErr {
            NSLog("Error: Failed to create administration authorization due to error \(authErr).")
        }

        if auth == nil {
            NSLog("Error: No authorization has been granted to modify network configuration.")
        }


		if let data = UserDefaults.standard.data(forKey: MetaDNS.savedDNSKey),
		   let saved = try? JSONDecoder().decode([String: [String]].self, from: data) {
			self.savedDNS = saved
		}

        // A failed authorization disables DNS writes, not the XPC service.
        if authErr != noErr, let auth {
            AuthorizationFree(auth, AuthorizationFlags())
        }
        authRef = authErr == noErr ? auth : nil

        super.init()
    }

    deinit {
        if let authRef {
            AuthorizationFree(authRef, AuthorizationFlags())
        }
    }

	@objc func setCustomDNS(_ dns: String) {
		customDNS = dns
	}

    enum DNSPreferencesError: LocalizedError {
        case unavailable, busy, servicesUnavailable, invalidConfiguration, stage, commit, apply

        var errorDescription: String? {
            switch self {
            case .unavailable: return "Could not open authorized DNS settings."
            case .busy: return "DNS settings are currently locked."
            case .servicesUnavailable: return "Could not find every affected network service in the current network location."
            case .invalidConfiguration: return "Could not read a network service’s DNS settings."
            case .stage: return "Could not stage DNS changes."
            case .commit: return "Could not save DNS changes."
            case .apply: return "Could not apply DNS changes."
            }
        }
    }

    @discardableResult
    func hijackDNS() throws -> Bool {
        try withLockedPreferences { preferences in
            let protocols = try dnsProtocols(in: preferences, required: nil)
            var originalDNS = savedDNS
            var changes = [String: [String]]()
            for (id, service) in protocols {
                let current = try Self.configuredDNS(in: service.configuration)
                guard current != [customDNS] else { continue }
                originalDNS[id] = current
                changes[id] = [customDNS]
            }
            guard !changes.isEmpty else { return false }

            // Persist the complete snapshot before making any changes. Services
            // from another network location must not be dropped on a new enable.
            let data = try JSONEncoder().encode(originalDNS)
            UserDefaults.standard.set(data, forKey: Self.savedDNSKey)
            savedDNS = originalDNS
            try Self.writeChanges(changes,
                                  stage: { try Self.stageDNS($1, for: $0, in: protocols) },
                                  commit: { try Self.commit(preferences) },
                                  apply: { try Self.apply(preferences) })
            return true
        }
    }

    @discardableResult
    func revertDNS() throws -> Bool {
        guard !savedDNS.isEmpty else { return false }

        var remainingSnapshot = savedDNS
        let restored = try withLockedPreferences { preferences in
            let protocols = try dnsProtocols(in: preferences, required: Set(remainingSnapshot.keys))
            return try Self.restoreSnapshot(
                &remainingSnapshot,
                appliedDNS: [customDNS],
                read: { id in
                    guard let service = protocols[id] else { throw DNSPreferencesError.servicesUnavailable }
                    return try Self.configuredDNS(in: service.configuration)
                },
                stage: { try Self.stageDNS($1, for: $0, in: protocols) },
                commit: { try Self.commit(preferences) },
                apply: { try Self.apply(preferences) }
            )
        }

        // A failed read, stage, commit or apply never reaches this point.
        savedDNS = remainingSnapshot
        UserDefaults.standard.removeObject(forKey: Self.savedDNSKey)
        return restored
    }

    static func restoreSnapshot(
        _ snapshot: inout [String: [String]],
        appliedDNS: [String],
        read: (String) throws -> [String],
        stage: (String, [String]) throws -> Void,
        commit: () throws -> Void,
        apply: () throws -> Void
    ) throws -> Bool {
        guard !snapshot.isEmpty else { return false }

        var changes = [String: [String]]()
        var requiresApply = false
        for id in snapshot.keys.sorted() {
            guard let original = snapshot[id] else { continue }
            let current = try read(id)
            if current == original {
                // A previous commit may have succeeded and its apply failed.
                // Confirm apply even if the persisted value is already restored.
                requiresApply = true
            } else if current == appliedDNS {
                changes[id] = original
            }
            // Otherwise something else owns this service's DNS. Leave it alone.
        }

        try writeChanges(changes, stage: stage, commit: commit, apply: apply,
                         applyIfUnchanged: requiresApply)
        snapshot.removeAll()
        return requiresApply || !changes.isEmpty
    }

    private static func writeChanges(
        _ changes: [String: [String]],
        stage: (String, [String]) throws -> Void,
        commit: () throws -> Void,
        apply: () throws -> Void,
        applyIfUnchanged: Bool = false
    ) throws {
        for id in changes.keys.sorted() {
            if let dns = changes[id] { try stage(id, dns) }
        }
        if !changes.isEmpty { try commit() }
        if !changes.isEmpty || applyIfUnchanged { try apply() }
    }

    private func withLockedPreferences<T>(_ body: (SCPreferences) throws -> T) throws -> T {
        guard let authRef, let preferences = SCPreferencesCreateWithAuthorization(
            nil, "com.metacubex.ClashX.ProxyConfigHelper.config" as CFString, nil, authRef
        ) else { throw DNSPreferencesError.unavailable }

        // Do not hang the helper's main actor behind another settings writer.
        guard SCPreferencesLock(preferences, false) else { throw DNSPreferencesError.busy }
        defer { SCPreferencesUnlock(preferences) }
        SCPreferencesSynchronize(preferences)
        return try body(preferences)
    }

    private struct DNSService {
        let dnsProtocol: SCNetworkProtocol
        let configuration: [String: Any]
    }

    private func dnsProtocols(
        in preferences: SCPreferences,
        required: Set<String>?
    ) throws -> [String: DNSService] {
        guard let currentSet = SCNetworkSetCopyCurrent(preferences),
              let services = SCNetworkSetCopyServices(currentSet) as? [SCNetworkService],
              let settings = SCPreferencesGetValue(preferences, kSCPrefNetworkServices) as? [String: Any]
        else { throw DNSPreferencesError.servicesUnavailable }

        var protocols = [String: DNSService]()
        for service in services {
            guard let id = SCNetworkServiceGetServiceID(service) as? String else {
                throw DNSPreferencesError.servicesUnavailable
            }
            if let required, !required.contains(id) { continue }

            guard let serviceSettings = settings[id] as? [String: Any] else {
                throw DNSPreferencesError.invalidConfiguration
            }
            if required == nil {
                guard let interface = serviceSettings["Interface"] as? [String: Any],
                      let hardware = interface["Hardware"] as? String,
                      ["AirPort", "Wi-Fi", "Ethernet"].contains(hardware) else { continue }
            }

            // The API's protocol configuration getter returns nil for both an
            // effectively empty configuration and an error. Read the raw entity
            // under the lock so a present empty DHCP dictionary stays distinct.
            let dnsProtocol = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeDNS)
            guard let configuration = try Self.rawDNSConfiguration(
                serviceSettings[kSCNetworkProtocolTypeDNS as String],
                protocolExists: dnsProtocol != nil,
                required: required != nil || savedDNS[id] != nil
            ), let dnsProtocol else { continue }
            protocols[id] = DNSService(dnsProtocol: dnsProtocol, configuration: configuration)
        }

        // A service not in the current location may return later. Never silently
        // discard its snapshot or partially restore the current location.
        if let required, required != Set(protocols.keys) {
            throw DNSPreferencesError.servicesUnavailable
        }
        return protocols
    }

    static func rawDNSConfiguration(_ entity: Any?, protocolExists: Bool, required: Bool) throws -> [String: Any]? {
        guard protocolExists else {
            if required || entity != nil { throw DNSPreferencesError.invalidConfiguration }
            return nil
        }
        guard let entity else { return [:] } // A present protocol can use default DHCP settings.
        guard let configuration = entity as? [String: Any] else { throw DNSPreferencesError.invalidConfiguration }
        return configuration
    }

    static func configuredDNS(in configuration: [String: Any]) throws -> [String] {
        let key = kSCPropNetDNSServerAddresses as String
        guard let addresses = configuration[key] else { return [] }
        guard let dns = addresses as? [String] else { throw DNSPreferencesError.invalidConfiguration }
        return dns
    }

    private static func stageDNS(_ dns: [String], for id: String, in protocols: [String: DNSService]) throws {
        guard let service = protocols[id] else { throw DNSPreferencesError.servicesUnavailable }
        let config = stagedDNSConfiguration(service.configuration, dns: dns)
        guard SCNetworkProtocolSetConfiguration(service.dnsProtocol, config as CFDictionary)
        else { throw DNSPreferencesError.stage }
    }

    static func stagedDNSConfiguration(_ configuration: [String: Any], dns: [String]) -> [String: Any] {
        var config = configuration
        // No explicit addresses means the network service can use DHCP again.
        config[kSCPropNetDNSServerAddresses as String] = dns.isEmpty ? nil : dns
        return config
    }

    private static func commit(_ preferences: SCPreferences) throws {
        guard SCPreferencesCommitChanges(preferences) else { throw DNSPreferencesError.commit }
    }

    private static func apply(_ preferences: SCPreferences) throws {
        guard SCPreferencesApplyChanges(preferences) else { throw DNSPreferencesError.apply }
    }

    func flushDnsCache() async {
        if #available(OSX 10.15, *) {
            await Command(cmd: "/usr/bin/dscacheutil", args: ["-flushcache"]).run()
        }
        await Command(cmd: "/usr/bin/killall", args: ["-HUP", "mDNSResponder"]).run()

        print("flushDnsCache")
    }
}
