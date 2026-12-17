//
//  MetaDNS.swift
//  ClashX



import Cocoa
import SystemConfiguration

// https://github.com/zhuhaow/Specht2/blob/main/app/me.zhuhaow.Specht2.proxy-helper/ProxyHelper.swift

class MetaDNS: NSObject {
	private var customDNS = "8.8.8.8"

    static let savedDNSKey = "ProxyConfigHelper.SavedSystemDNSs"
    private static let ownershipKey = "ProxyConfigHelper.DNSOwnership.v1"

    struct DNSOwnership: Codable, Equatable {
        var lastWritten: [String]
        var needsApply: Bool
    }

    private struct PersistedOwnership: Codable {
        let originalSnapshot: Data
        let services: [String: DNSOwnership]
    }

    private var savedDNS = [String: [String]]()
    private var ownership = [String: DNSOwnership]()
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


        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.savedDNSKey),
           let saved = try? JSONDecoder().decode([String: [String]].self, from: data) {
            savedDNS = saved
            if let ownershipData = defaults.data(forKey: Self.ownershipKey),
               let previous = try? JSONDecoder().decode(PersistedOwnership.self, from: ownershipData),
               previous.originalSnapshot == data {
                ownership = previous.services.filter { saved[$0.key] != nil }
            }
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
        case unavailable, busy, servicesUnavailable, invalidConfiguration, snapshot, stage, commit, apply

        var errorDescription: String? {
            switch self {
            case .unavailable: return "Could not open authorized DNS settings."
            case .busy: return "DNS settings are currently locked."
            case .servicesUnavailable: return "Could not find every affected network service in the current network location."
            case .invalidConfiguration: return "Could not read a network service’s DNS settings."
            case .snapshot: return "Could not save the DNS recovery snapshot."
            case .stage: return "Could not stage DNS changes."
            case .commit: return "Could not save DNS changes."
            case .apply: return "Could not apply DNS changes."
            }
        }
    }

    private func persistSnapshot(
        _ original: [String: [String]],
        ownership: [String: DNSOwnership]
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(original)
        let ownershipData = try encoder.encode(PersistedOwnership(originalSnapshot: data, services: ownership))
        let defaults = UserDefaults.standard
        // Keep the original key and format readable by a downgraded helper.
        // A torn write or changed legacy snapshot must not grant ownership.
        if original.isEmpty {
            defaults.removeObject(forKey: Self.ownershipKey)
            defaults.removeObject(forKey: Self.savedDNSKey)
        } else {
            defaults.set(data, forKey: Self.savedDNSKey)
            defaults.set(ownershipData, forKey: Self.ownershipKey)
        }
        guard defaults.synchronize() else { throw DNSPreferencesError.snapshot }
        savedDNS = original
        self.ownership = ownership
    }

    struct EnablePlan {
        var originals: [String: [String]]
        var ownership: [String: DNSOwnership]
        var changes = [String: [String]]()
        var needsApply = false
    }

    static func planEnable(
        originals: [String: [String]],
        ownership: [String: DNSOwnership],
        current: [String: [String]],
        requested: [String]
    ) -> EnablePlan {
        var plan = EnablePlan(originals: originals, ownership: ownership)
        for (id, value) in current {
            if let original = originals[id] {
                if let owned = ownership[id] {
                    // Preserve the first original on a replacement of a known write.
                    guard value == owned.lastWritten else {
                        plan.ownership.removeValue(forKey: id)
                        continue
                    }
                    plan.needsApply = plan.needsApply || owned.needsApply
                } else {
                    // An old backup alone is not proof of what the helper wrote.
                    // Retry only if the service is still at its recorded baseline.
                    guard value == original else { continue }
                }
            } else {
                // Matching an override by chance does not make it ours.
                guard value != requested else { continue }
                plan.originals[id] = value
            }
            if value != requested { plan.changes[id] = requested }
        }
        return plan
    }

    @discardableResult
    func hijackDNS() throws -> Bool {
        try withLockedPreferences { preferences in
            let protocols = try dnsProtocols(in: preferences, required: nil)
            let current = try protocols.mapValues { try Self.configuredDNS(in: $0.configuration) }
            let plan = Self.planEnable(originals: savedDNS, ownership: ownership, current: current,
                                       requested: [customDNS])
            if plan.originals != savedDNS || plan.ownership != ownership {
                try persistSnapshot(plan.originals, ownership: plan.ownership)
            }
            guard !plan.changes.isEmpty || plan.needsApply else { return false }
            try Self.writeChanges(plan.changes,
                                  stage: { try Self.stageDNS($1, for: $0, in: protocols) },
                                  commit: {
                                      try Self.commit(preferences)
                                      var committed = self.ownership
                                      for (id, dns) in plan.changes {
                                          committed[id] = DNSOwnership(lastWritten: dns, needsApply: true)
                                      }
                                      try self.persistSnapshot(plan.originals, ownership: committed)
                                  },
                                  apply: { try Self.apply(preferences) },
                                  applyIfUnchanged: plan.needsApply)

            var confirmed = ownership
            for id in current.keys {
                if let entry = confirmed[id], entry.needsApply {
                    confirmed[id]?.needsApply = false
                }
            }
            if confirmed != ownership { try persistSnapshot(savedDNS, ownership: confirmed) }
            return true
        }
    }

    @discardableResult
    func revertDNS() throws -> Bool {
        guard !savedDNS.isEmpty else { return false }

        return try withLockedPreferences { preferences in
            let protocols = try dnsProtocols(in: preferences, required: Set(savedDNS.keys))
            let current = try protocols.mapValues { try Self.configuredDNS(in: $0.configuration) }
            let plan = Self.planRestore(originals: savedDNS, ownership: ownership, current: current)
            try Self.writeChanges(plan.changes,
                                  stage: { try Self.stageDNS($1, for: $0, in: protocols) },
                                  commit: { try Self.commit(preferences) },
                                  apply: { try Self.apply(preferences) },
                                  applyIfUnchanged: plan.needsApply)
            // A failed read, stage, commit or apply retains both snapshots.
            if plan.originals != savedDNS || plan.ownership != ownership {
                try persistSnapshot(plan.originals, ownership: plan.ownership)
            }
            return plan.needsApply || !plan.changes.isEmpty
        }
    }

    static func planRestore(
        originals: [String: [String]],
        ownership: [String: DNSOwnership],
        current: [String: [String]]
    ) -> EnablePlan {
        var plan = EnablePlan(originals: originals, ownership: ownership)
        for (id, original) in originals {
            guard let value = current[id] else { continue }
            if value == original {
                // A previous restore commit may have succeeded before apply failed.
                plan.needsApply = plan.needsApply || ownership[id] != nil
            } else {
                guard let owned = ownership[id] else { continue }
                if value == owned.lastWritten { plan.changes[id] = original }
                // A differing value belongs to another writer; never restore over it.
            }
            plan.originals.removeValue(forKey: id)
            plan.ownership.removeValue(forKey: id)
        }
        return plan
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
