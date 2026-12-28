//
//  NetworkChangeNotifier.swift
//  ClashX
//
//  Created by yicheng on 2019/10/15.
//  Copyright © 2019 west2online. All rights reserved.
//

import Cocoa
import CoreWLAN
import SystemConfiguration

class NetworkChangeNotifier {
    static func proxyChangeStream() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let observer = NotificationCenter.default.addObserver(
                forName: .systemNetworkStatusDidChange,
                object: nil,
                queue: nil
            ) { _ in
                continuation.yield(())
            }

            continuation.onTermination = { _ in
                NotificationCenter.default.removeObserver(observer)
            }
        }
    }

    static func ipAddressStream(allowIPV6: Bool = false) -> AsyncStream<String?> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let observer = NotificationCenter.default.addObserver(
                forName: .systemNetworkStatusIPUpdate,
                object: nil,
                queue: nil
            ) { _ in
                continuation.yield(getPrimaryIPAddress(allowIPV6: allowIPV6))
            }

            continuation.onTermination = { _ in
                NotificationCenter.default.removeObserver(observer)
            }
        }
    }

    // MARK: - SCDynamicStore via DispatchQueue (no CFRunLoopRun)

    private static let proxyQueue = DispatchQueue(label: "com.clashx.proxy.networknotification", qos: .utility)
    private static let ipQueue = DispatchQueue(label: "com.clashx.ipv4.networknotification", qos: .utility)
    private static var proxyStore: SCDynamicStore?
    private static var ipStore: SCDynamicStore?
    private static var proxyDebounceWork: DispatchWorkItem?
    private static var ipDebounceWork: DispatchWorkItem?
    // Verification counters
    private static var proxyRawCount = 0
    private static var proxyPostCount = 0
    private static var ipRawCount = 0
    private static var ipPostCount = 0

    static func start() {
        guard proxyStore == nil, ipStore == nil else { return }
        Logger.log("[Notifier] start proxy/ip stores (utility qos)", level: .info)
        let proxyCallback: SCDynamicStoreCallBack = { _, _, _ in
            NetworkChangeNotifier.handleProxyStoreChange()
        }
        if let store = SCDynamicStoreCreate(nil, "com.clashx.proxy.networknotification" as CFString, proxyCallback, nil) {
            SCDynamicStoreSetNotificationKeys(store, nil, ["State:/Network/Global/Proxies" as CFString] as CFArray)
            SCDynamicStoreSetDispatchQueue(store, proxyQueue)
            proxyStore = store
        } else {
            Logger.log("Failed to create SCDynamicStore for Proxies", level: .warning)
        }
        let ipCallback: SCDynamicStoreCallBack = { _, _, _ in
            NetworkChangeNotifier.handleIPStoreChange()
        }
        if let store = SCDynamicStoreCreate(nil, "com.clashx.ipv4.networknotification" as CFString, ipCallback, nil) {
            SCDynamicStoreSetNotificationKeys(store, nil, ["State:/Network/Global/IPv4" as CFString, "State:/Network/Global/IPv6" as CFString] as CFArray)
            SCDynamicStoreSetDispatchQueue(store, ipQueue)
            ipStore = store
        } else {
            Logger.log("Failed to create SCDynamicStore for IPv4", level: .warning)
        }
    }

    static func stop() {
        if let store = proxyStore {
            SCDynamicStoreSetNotificationKeys(store, nil, nil)
            SCDynamicStoreSetDispatchQueue(store, nil)
        }
        if let store = ipStore {
            SCDynamicStoreSetNotificationKeys(store, nil, nil)
            SCDynamicStoreSetDispatchQueue(store, nil)
        }
        proxyQueue.sync {
            proxyDebounceWork?.cancel()
            proxyDebounceWork = nil
        }
        ipQueue.sync {
            ipDebounceWork?.cancel()
            ipDebounceWork = nil
        }
        proxyStore = nil
        ipStore = nil
        Logger.log("[Notifier] stop", level: .info)
    }

    private static func handleProxyStoreChange() {
        // Already on proxyQueue via SCDynamicStoreSetDispatchQueue
        proxyRawCount += 1
        proxyDebounceWork?.cancel()
        var work: DispatchWorkItem!
        work = DispatchWorkItem {
            proxyPostCount += 1
            let coalesced = proxyRawCount - proxyPostCount
            if coalesced > 0 {
                Logger.log("[Notifier] proxy coalesced \(coalesced) raw=\(proxyRawCount) → POST #\(proxyPostCount)", level: .info)
            }
            NotificationCenter.default.post(name: .systemNetworkStatusDidChange, object: nil)
            if proxyDebounceWork === work { proxyDebounceWork = nil }
        }
        proxyDebounceWork = work
        proxyQueue.asyncAfter(deadline: .now() + .milliseconds(200), execute: work)
    }

    private static func handleIPStoreChange() {
        // Already on ipQueue
        ipRawCount += 1
        ipDebounceWork?.cancel()
        var work: DispatchWorkItem!
        work = DispatchWorkItem {
            ipPostCount += 1
            let coalesced = ipRawCount - ipPostCount
            if coalesced > 0 {
                Logger.log("[Notifier] ip coalesced \(coalesced) raw=\(ipRawCount) → POST #\(ipPostCount)", level: .info)
            }
            NotificationCenter.default.post(name: .systemNetworkStatusIPUpdate, object: nil)
            if ipDebounceWork === work { ipDebounceWork = nil }
        }
        ipDebounceWork = work
        ipQueue.asyncAfter(deadline: .now() + .milliseconds(200), execute: work)
    }

    @objc static func onWakeNote(note: NSNotification) {
        NotificationCenter.default.post(name: .systemNetworkStatusIPUpdate, object: nil)

        Task { @MainActor in
            try? await Task.sleep(seconds: 1)
            NotificationCenter.default.post(name: .systemNetworkStatusDidChange, object: nil)
        }
    }

    static func getRawProxySetting() -> [String: AnyObject] {
        return CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: AnyObject] ?? [:]
    }

    static func currentSystemProxySetting() -> (UInt, UInt, UInt) {
        let proxiesSetting = getRawProxySetting()
        func activePort(_ enabledKey: CFString, _ portKey: CFString) -> UInt {
            guard (proxiesSetting[enabledKey as String] as? NSNumber)?.boolValue == true,
                  let port = proxiesSetting[portKey as String] as? UInt,
                  (1...65535).contains(port) else { return 0 }
            return port
        }
        return (
            activePort(kCFNetworkProxiesHTTPEnable, kCFNetworkProxiesHTTPPort),
            activePort(kCFNetworkProxiesHTTPSEnable, kCFNetworkProxiesHTTPSPort),
            activePort(kCFNetworkProxiesSOCKSEnable, kCFNetworkProxiesSOCKSPort)
        )
    }

    private static func matchesLocalProxy(
        _ settings: [String: Any], _ port: Int, _ enabledKey: CFString,
        _ hostKey: CFString, _ portKey: CFString, allowMissing: Bool = false
    ) -> Bool {
        let enabled = (settings[enabledKey as String] as? NSNumber)?.boolValue == true
        guard port > 0 else { return !allowMissing && !enabled }
        return enabled && settings[hostKey as String] as? String == "127.0.0.1" &&
            settings[portKey as String] as? Int == port
    }

    private static func matchesClashProxy(
        _ settings: [String: Any], httpPort: Int, socksPort: Int, partial: Bool
    ) -> Bool {
        guard httpPort > 0 || socksPort > 0 else { return false }
        let http = matchesLocalProxy(settings, httpPort, kCFNetworkProxiesHTTPEnable,
                                     kCFNetworkProxiesHTTPProxy, kCFNetworkProxiesHTTPPort, allowMissing: partial)
        let https = matchesLocalProxy(settings, httpPort, kCFNetworkProxiesHTTPSEnable,
                                      kCFNetworkProxiesHTTPSProxy, kCFNetworkProxiesHTTPSPort, allowMissing: partial)
        let socks = matchesLocalProxy(settings, socksPort, kCFNetworkProxiesSOCKSEnable,
                                      kCFNetworkProxiesSOCKSProxy, kCFNetworkProxiesSOCKSPort, allowMissing: partial)
        return partial ? (http || https || socks) : (http && https && socks)
    }

    static func isCurrentSystemSetToClash(looser: Bool = false) -> Bool {
        guard let config = ConfigManager.shared.currentConfig else { return false }
        return isCurrentSystemSetToClash(for: config, looser: looser)
    }

    static func isCurrentSystemSetToClash(for config: ClashConfig, looser: Bool = false) -> Bool {
        matchesClashProxy(getRawProxySetting(), httpPort: config.usedHttpPort,
                         socksPort: config.usedSocksPort, partial: looser)
    }

    static func hasInterfaceProxySetToClash() -> Bool {
        guard let config = ConfigManager.shared.currentConfig,
              let prefRef = SCPreferencesCreate(nil, "ClashX" as CFString, nil),
              let sets = SCPreferencesGetValue(prefRef, kSCPrefNetworkServices) else { return false }
        for key in sets.allKeys {
            let dict = sets[key] as? NSDictionary
            if let proxies = dict?["Proxies"] as? [String: Any],
               matchesClashProxy(proxies, httpPort: config.usedHttpPort,
                                 socksPort: config.usedSocksPort, partial: true) {
                return true
            }
        }
        return false
    }

    /// The helper's EnableProxy writes every eligible service, not only the active
    /// interface. Recovery must never use it while an unrelated proxy or PAC is
    /// configured on ANY of those services.
    static func canRestoreLocalProxy(for config: ClashConfig, previous: ClashConfig?) -> Bool {
        guard let global = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any],
              let preferences = SCPreferencesCreate(nil, "ClashX recovery" as CFString, nil),
              let services = SCPreferencesGetValue(preferences, kSCPrefNetworkServices) as? [String: Any],
              !services.isEmpty else { return false }

        let httpPorts = Set([config.usedHttpPort, previous?.usedHttpPort ?? 0].filter { $0 > 0 })
        let socksPorts = Set([config.usedSocksPort, previous?.usedSocksPort ?? 0].filter { $0 > 0 })
        func safe(_ settings: [String: Any]) -> Bool {
            Self.canRecoverProxySettings(settings, httpPorts: httpPorts, socksPorts: socksPorts)
        }
        guard safe(global) else { return false }

        var eligibleCount = 0
        for value in services.values {
            guard let service = value as? [String: Any] else { return false }
            let interface = service["Interface"] as? [String: Any]
            let hardware = interface?["Hardware"] as? String
            guard !Settings.filterInterface || ["AirPort", "Wi-Fi", "Ethernet"].contains(hardware ?? "") else { continue }
            eligibleCount += 1
            if let value = service["Proxies"] {
                guard let proxies = value as? [String: Any], safe(proxies) else { return false }
            }
        }
        return eligibleCount > 0
    }

    /// A disabled proxy or a partial set of our own loopback listeners is safe.
    /// Unknown active proxy protocols, auto-discovery/PAC and scoped foreign
    /// settings conservatively veto automatic restoration.
    static func canRecoverProxySettings(
        _ settings: [String: Any], httpPorts: Set<Int>, socksPorts: Set<Int>
    ) -> Bool {
        let allowed = [
            "HTTPEnable": ("HTTPProxy", "HTTPPort", httpPorts),
            "HTTPSEnable": ("HTTPSProxy", "HTTPSPort", httpPorts),
            "SOCKSEnable": ("SOCKSProxy", "SOCKSPort", socksPorts)
        ]
        for (key, value) in settings {
            if key == "__SCOPED__" || key == "__SUPPLEMENTAL__" {
                guard let nested = value as? [String: Any] else { return false }
                for item in nested.values {
                    guard let proxy = item as? [String: Any],
                          canRecoverProxySettings(proxy, httpPorts: httpPorts, socksPorts: socksPorts) else { return false }
                }
                continue
            }
            guard key.hasSuffix("Enable") else { continue }
            guard let flag = value as? NSNumber else { return false }
            guard flag.boolValue else { continue }
            guard let (hostKey, portKey, ports) = allowed[key],
                  settings[hostKey] as? String == "127.0.0.1",
                  let port = settings[portKey] as? NSNumber,
                  ports.contains(port.intValue) else { return false }
        }
        return true
    }

    /// Unlike the aggregate resolver (which may expose TUN DNS instead), inspect
    /// the configured DNS of the actual primary network service. nil means the
    /// service is not yet readable, so recovery must not guess.
    static func configuredPrimaryServiceDNS() -> [String]? {
        guard let store = SCDynamicStoreCreate(nil, "ClashX recovery" as CFString, nil, nil),
              let preferences = SCPreferencesCreate(nil, "ClashX recovery" as CFString, nil),
              let services = SCPreferencesGetValue(preferences, kSCPrefNetworkServices) as? [String: Any] else { return nil }
        let protocols = [kSCEntNetIPv4, kSCEntNetIPv6]
        for proto in protocols {
            let key = SCDynamicStoreKeyCreateNetworkGlobalEntity(nil, kSCDynamicStoreDomainState, proto)
            guard let entity = SCDynamicStoreCopyValue(store, key) as? [String: Any],
                  let id = entity[kSCDynamicStorePropNetPrimaryService as String] as? String,
                  let service = services[id] as? [String: Any] else { continue }
            guard let value = service[kSCEntNetDNS as String] else { return [] }
            guard let dns = value as? [String: Any] else { return nil }
            guard let addresses = dns[kSCPropNetDNSServerAddresses as String] else { return [] }
            return addresses as? [String]
        }
        return nil
    }

    /// A generic device name (for example "utun") is not evidence of failure.
    static func knownTunInterfaceIsMissing(_ device: String) -> Bool {
        guard device.hasPrefix("utun"), !device.dropFirst(4).isEmpty,
              device.dropFirst(4).allSatisfy(\.isNumber) else { return false }
        return if_nametoindex(device) == 0
    }

    static func getPrimaryInterface() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "ClashX" as CFString, nil, nil) else { return nil }
        for proto in [kSCEntNetIPv4, kSCEntNetIPv6] {
            let key = SCDynamicStoreKeyCreateNetworkGlobalEntity(nil, kSCDynamicStoreDomainState, proto)
            if let dict = SCDynamicStoreCopyValue(store, key) as? [String: Any],
               let interface = dict[kSCDynamicStorePropNetPrimaryInterface as String] as? String {
                return interface
            }
        }
        return nil
    }

    static func getPrimaryIsDhcp() -> Bool {
        let store = SCDynamicStoreCreate(nil, "ClashX" as CFString, nil, nil)
        if store == nil {
            return false
        }

        let key = SCDynamicStoreKeyCreateNetworkGlobalEntity(nil, kSCDynamicStoreDomainState, kSCEntNetIPv4)
        let dict = SCDynamicStoreCopyValue(store, key) as? [String: String]

        guard let serviceID = dict?[kSCDynamicStorePropNetPrimaryService as String] else { return false }
        let dhcpInfoKey = SCDynamicStoreKeyCreateNetworkServiceEntity(nil,
                                                                      kSCDynamicStoreDomainState,
                                                                      serviceID as CFString,
                                                                      kSCEntNetDHCP)
        let dhcpInfo = SCDynamicStoreCopyValue(store, dhcpInfoKey) as? [String: Any]
        return dhcpInfo != nil
    }

    static func getCurrentDns() -> [String] {
        let store = SCDynamicStoreCreate(nil, "ClashX" as CFString, nil, nil)
        if store == nil {
            return []
        }

        let key = SCDynamicStoreKeyCreateNetworkGlobalEntity(nil, kSCDynamicStoreDomainState, kSCEntNetDNS)
        let dnsArr = SCDynamicStoreCopyValue(store, key) as? [String: Any]
        return (dnsArr?[kSCPropNetDNSServerAddresses as String] as? [String]) ?? []
    }

    static func getPrimaryIPAddress(allowIPV6: Bool = false) -> String? {
        guard let primary = getPrimaryInterface() else {
            return nil
        }

        var ipv6: String?

        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        defer {
            freeifaddrs(ifaddr)
        }
        if getifaddrs(&ifaddr) == 0 {
            var ptr = ifaddr
            while ptr != nil {
                defer { ptr = ptr?.pointee.ifa_next }
                guard let interface = ptr?.pointee else { continue }
                let addrFamily = interface.ifa_addr.pointee.sa_family
                if addrFamily == UInt8(AF_INET) || addrFamily == UInt8(AF_INET6) {
                    let name = String(cString: interface.ifa_name)
                    if name == primary {
                        var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                        getnameinfo(interface.ifa_addr,
                                    socklen_t(interface.ifa_addr.pointee.sa_len),
                                    &hostname,
                                    socklen_t(hostname.count),
                                    nil,
                                    socklen_t(0),
                                    NI_NUMERICHOST)

                        let ip = String(cString: hostname)
                        if addrFamily == UInt8(AF_INET) {
                            return ip
                        } else {
                            ipv6 = "[\(ip)]"
                        }
                    }
                }
            }
        }
        return allowIPV6 ? ipv6 : nil
    }
}
