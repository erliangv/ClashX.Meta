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

	/// Resolve the true original DNS per service based on current system DNS and saved DNS.
	/// If system DNS matches customDNS (hijacked) and savedDNS is valid → trust savedDNS.
	/// Otherwise trust the system value (savedDNS is corrupted / missing / all match).
	private func resolveOriginalDNS(_ currentDNS: [String: [String]]) -> [String: [String]] {
		var resolved = [String: [String]]()
		for (serviceID, sysDNS) in currentDNS {
			let saved = savedDNS[serviceID]
			if sysDNS == [customDNS], let saved, saved != [customDNS] {
				resolved[serviceID] = saved
			} else {
				resolved[serviceID] = sysDNS
			}
		}
		return resolved
	}

    @objc func hijackDNS() {
        guard authRef != nil else { return }
		let currentDNS = getAllDns()
		savedDNS = resolveOriginalDNS(currentDNS)
		if let data = try? JSONEncoder().encode(savedDNS) {
			UserDefaults.standard.set(data, forKey: MetaDNS.savedDNSKey)
		}
		let alreadyHijacked = currentDNS.allSatisfy { $0.value == [customDNS] }
		guard !alreadyHijacked else { return }
		let dnsDic = currentDNS.reduce(into: [:]) { $0[$1.key] = [customDNS] }
		updateDNSConfigure(dnsDic)
    }
    
    @objc func revertDNS() {
		guard authRef != nil, !savedDNS.isEmpty else { return }
		let currentDNS = getAllDns()
		let resolved = resolveOriginalDNS(currentDNS)
		updateDNSConfigure(resolved)
		savedDNS.removeAll()
		UserDefaults.standard.removeObject(forKey: MetaDNS.savedDNSKey)
    }
    
    func getAllDns() -> [String: [String]] {
        var re = [String: [String]]()
        
        guard let prefs = SCPreferencesCreate(nil, "com.metacubex.ClashX.ProxyConfigHelper.preferences" as CFString, nil),
              let values = SCPreferencesGetValue(prefs, kSCPrefNetworkServices) as? [String: AnyObject] else {
            return re
        }
        
        values.reduce(into: [:]) {
            $0[$1.key] = $1.value.value(forKeyPath: "Interface.Hardware") as? String
        }.filter {
            ["AirPort", "Wi-Fi", "Ethernet"].contains($0.value)
        }.forEach {
            re[$0.key] = getDNSForServiceID($0.key)
        }
        
        return re
    }
    
    func getDNSForServiceID(_ serviceID:String) -> [String] {
        let serviceSetupDNSKey = "Setup:/Network/Service/\(serviceID)/DNS" as CFString
        let dynmaicStore =  SCDynamicStoreCreate(kCFAllocatorSystemDefault, "com.metacubex.ClashX.ProxyConfigHelper.dns" as CFString, nil, nil)
        
        return SCDynamicStoreCopyValue(dynmaicStore, serviceSetupDNSKey)?[kSCPropNetDNSServerAddresses] as? [String] ?? []
    }
    
    
    func flushDnsCache() async {
        if #available(OSX 10.15, *) {
            await Command(cmd: "/usr/bin/dscacheutil", args: ["-flushcache"]).run()
        }
        await Command(cmd: "/usr/bin/killall", args: ["-HUP", "mDNSResponder"]).run()
        
        print("flushDnsCache")
    }

    private func updateDNSConfigure(_ dnsDic: [String: [String]]) {

        guard let authRef,
              let prefRef = SCPreferencesCreateWithAuthorization(
            nil,
            "com.metacubex.ClashX.ProxyConfigHelper.config" as CFString,
            nil,
            authRef) else {
            NSLog("Error: Failed to obtain preference ref.")
            return
        }

        guard SCPreferencesLock(prefRef, true) else {
            NSLog("Error: Failed to obtain lock to preference.")
            return
        }

        defer {
            SCPreferencesUnlock(prefRef)
        }

        guard let networks = SCNetworkSetCopyCurrent(prefRef),
              let services = SCNetworkSetCopyServices(networks) as? [SCNetworkService] else {
            NSLog("Error: Failed to load network services.")
            return
        }
        
        let type = kSCNetworkProtocolTypeDNS

        services.forEach { service in
            guard let id = SCNetworkServiceGetServiceID(service) as? String,
                  let dns = dnsDic[id] else {
                return
            }
            
            
            guard let protoc = SCNetworkServiceCopyProtocol(service, type) else {
                NSLog("Error: Failed to obtain \(type) settings for \(SCNetworkServiceGetName(service)!)")
                return
            }

            let config = SCNetworkProtocolGetConfiguration(protoc)

            let dic = (config as NSDictionary?)?.mutableCopy() as? NSMutableDictionary ?? NSMutableDictionary()
            
            dic["ServerAddresses"] = dns

            guard SCNetworkProtocolSetConfiguration(protoc, dic as CFDictionary) else {
                NSLog("Error: Failed to set \(type) settings for \(SCNetworkServiceGetName(service)!)")
                return
            }

            NSLog("Set \(type) settings for \(SCNetworkServiceGetName(service)!)")
        }


        guard SCPreferencesCommitChanges(prefRef) else {
            NSLog("Error: Failed to commit preference change")
            return
        }

        guard SCPreferencesApplyChanges(prefRef) else {
            NSLog("Error: Failed to apply preference change")
            return
        }
    }
}
