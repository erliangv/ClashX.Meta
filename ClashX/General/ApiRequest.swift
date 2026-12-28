//
//  ApiRequest.swift
//  ClashX
//
//  Created by CYC on 2018/7/30.
//  Copyright © 2018年 yichengchen. All rights reserved.
//

import Cocoa

import SwiftyJSON
import Foundation
import NIOHTTP1
import NIOCore
import Yams

typealias ErrorString = String

struct ClashVersion: Decodable {
	let version: String
	let meta: Bool?
}

class ApiRequest {
    static let shared = ApiRequest()

    private var proxyRespCache: ClashProxyResp?
    
    private lazy var logQueue = DispatchQueue(label: "com.ClashX.core.log")

    @objc enum ProviderType: Int {
        case rule, proxy

        func apiString() -> String {
            self == .proxy ? "proxies" : "rules"
        }

        func logString() -> String {
            self == .proxy ? "Proxy" : "Rule"
        }
    }

    private init() {
    }

    @discardableResult
    private static func req(
        _ url: String,
        method: HTTPMethod = .GET,
        parameters: [String: Any]? = nil,
        encoding: ApiParameterEncoding = .default,
        requiresCoreRunning: Bool = true,
        requiresLocalCore: Bool = false,
        timeout: TimeAmount? = nil
    ) async -> ApiRequestTransport.Handle {
        await ApiRequestTransport.req(
            url,
            method: method,
            parameters: parameters,
            encoding: encoding,
            requiresCoreRunning: requiresCoreRunning,
            requiresLocalCore: requiresLocalCore,
            timeout: timeout
        )
    }

    static func findConfigPath(configName: String) async -> String? {
        if ICloudManager.shared.useICloudRelay.value {
            guard let url = await ICloudManager.shared.getUrl() else {
                return nil
            }
            return url.appendingPathComponent(Paths.configFileName(for: configName)).path
        } else {
            return Paths.localConfigPath(for: configName)
        }
    }

    private static func flushFakeipCacheResult() async -> Bool {
        Logger.log("FlushFakeipCache")

        let success: Bool

        let response = await req("/cache/fakeip/flush", method: .POST)
            .response
        success = response.httpResponse?.statusCode == 204

        Logger.log("FlushFakeipCache \(success ? "success" : "failed")")
        return success
    }

    private static func flushDNSCacheResult() async -> Bool {
        Logger.log("FlushDNSCache")

        let success: Bool

        let response = await req("/cache/dns/flush", method: .POST)
            .response
        success = response.httpResponse?.statusCode == 204

        Logger.log("FlushDNSCache \(success ? "success" : "failed")")
        return success
    }

    static func requestVersion(timeout: TimeAmount? = nil) async -> ClashVersion? {
        do {
            return try await req("/version", requiresCoreRunning: false, timeout: timeout)
                .validate()
                .responseDecodable(ClashVersion.self)
        } catch {
            Logger.log("Request Version failed, \(error)", level: .error)
            return nil
        }
    }

    static func requestConfig() async -> ClashConfig? {
        do {
            return try await req("/configs")
                .validate()
                .responseDecodable(ClashConfig.self)
        } catch {
            Logger.log(error.localizedDescription)
            await MainActor.run {
                UserNotificationCenter.shared.post(title: "Error", info: error.localizedDescription)
            }
            return nil
        }
    }

    static func localListenerConfig(in session: ApiRequestTransport.LocalCoreSession) async -> ClashConfig? {
        try? await ApiRequestTransport.req(
            "/configs", requiresLocalCore: true, timeout: .seconds(4), localSession: session
        ).validate().responseDecodable(ClashConfig.self)
    }

    static func patchLocalListenerPorts(_ ports: [String: Int],
                                        in session: ApiRequestTransport.LocalCoreSession) async -> Bool {
        let response = await ApiRequestTransport.req(
            "/configs", method: .PATCH, parameters: ports, encoding: .json,
            requiresLocalCore: true, timeout: .seconds(4), localSession: session
        ).validate().response
        return response.httpResponse?.statusCode == 204
    }

    static func patchLocalTunStack(_ stack: ClashTunStack, enable: Bool,
                                   in session: ApiRequestTransport.LocalCoreSession) async -> Bool {
        // Mihomo's tun PATCH schema uses a non-optional Bool for enable.
        // Omitting it while changing the stack disables a running TUN.
        let tun: [String: Any] = ["stack": stack.rawValue, "enable": enable]
        let response = await ApiRequestTransport.req(
            "/configs", method: .PATCH, parameters: ["tun": tun], encoding: .json,
            requiresLocalCore: true, timeout: .seconds(15), localSession: session
        ).validate().response
        return response.error == nil && response.httpResponse?.statusCode == 204
    }

    static func requestConfigUpdate(configName: String) async -> ErrorString? {
        do {
            let path = try await ConfigOverride.shared.composeConfig(configName: configName)
            return await requestConfigUpdate(configPath: path).diagnostic
        } catch is CancellationError {
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    // Mihomo's non-forced config reload intentionally retains its existing listeners.
    // Apply the profile's LAN settings without resetting the resolved proxy ports.
    private static func lanSettings(forConfigAt path: String) -> [String: Any]? {
        guard let yaml = try? String(contentsOfFile: path, encoding: .utf8),
              let profile = try? Yams.load(yaml: yaml) as? [String: Any] else { return nil }

        func setting<T>(_ key: String, default fallback: T) -> T? {
            guard let value = profile[key], !(value is NSNull) else { return fallback }
            return value as? T
        }
        guard let allow = setting("allow-lan", default: false),
              let bind = setting("bind-address", default: "*"),
              let allowed = setting("lan-allowed-ips", default: ["0.0.0.0/0", "::/0"]),
              let denied = setting("lan-disallowed-ips", default: [String]()),
              let skipAuth = setting("skip-auth-prefixes", default: [String]()) else { return nil }

        return [
            "allow-lan": allow,
            "bind-address": bind,
            "lan-allowed-ips": allowed,
            "lan-disallowed-ips": denied,
            "skip-auth-prefixes": skipAuth
        ]
    }

    enum ConfigUpdateResult {
        case applied(lanWarning: ErrorString?)
        case rejected(ErrorString)

        var diagnostic: ErrorString? {
            switch self {
            case .applied(let warning): return warning
            case .rejected(let error): return error
            }
        }
    }

    static func requestConfigUpdate(configPath: String) async -> ConfigUpdateResult {
        let placeHolderErrorDesp = "Error occoured, Please try to fix it by restarting ClashX. "
        // Every caller passes an absolute path prepared on this Mac.
        guard RemoteControlManager.selectConfig == nil else {
            return .rejected(NSLocalizedString(
                "Select the local controller before reloading a local configuration.",
                comment: ""
            ))
        }
        guard let lanParameters = lanSettings(forConfigAt: configPath) else {
            return .rejected("Unable to read local configuration for LAN settings.")
        }

        let response = await req(
                "/configs",
                method: .PUT,
                parameters: ["Path": configPath],
                encoding: .json,
                requiresLocalCore: true
            )
            .response

        if response.httpResponse?.statusCode == 204 {
            let lan = await req("/configs", method: .PATCH, parameters: lanParameters, encoding: .json,
                                requiresLocalCore: true)
                .validate()
                .response
            if let error = lan.error {
                Logger.log("Apply profile LAN settings failed: \(error.localizedDescription)", level: .error)
                return .applied(lanWarning: error.localizedDescription)
            }
            return .applied(lanWarning: nil)
        }

        let err = JSON(response.data ?? Data())["message"].string
            ?? response.error?.localizedDescription
            ?? placeHolderErrorDesp
        Logger.log(err)
        return .rejected(err)
    }

    static func updateOutBoundMode(mode: ClashProxyMode) async -> Bool {
        let response = await req(
            "/configs",
            method: .PATCH,
            parameters: ["mode": mode.rawValue],
            encoding: .json
        )
        .validate()
        .response
        return response.error == nil
    }

    static func updateLogLevel(level: ClashLogLevel) async -> Bool {
        let response = await req(
            "/configs",
            method: .PATCH,
            parameters: ["log-level": level.rawValue],
            encoding: .json
        )
        .validate()
        .response
        return response.error == nil
    }

    static func requestProxyGroupList() async -> ClashProxyResp {
        let proxies: ClashProxyResp

        do {
            let data = try await req("/proxies")
                .validate()
                .responseData
            proxies = ClashProxyResp(data)
        } catch {
            Logger.log(error.localizedDescription)
            proxies = ClashProxyResp(nil)
        }

        ApiRequest.shared.proxyRespCache = proxies
        return proxies
    }

    static func requestProxyProviderList() async -> ClashProviderResp {
        do {
            return try await req("/providers/proxies")
                .validate()
                .responseDecodable(ClashProviderResp.self)
        } catch {
            Logger.log("requestProxyProviderList error \(error.localizedDescription)")
            return ClashProviderResp()
        }
    }

    static func getAllProxyList() async -> [ClashProxyName] {
        let proxyInfo = await requestProxyGroupList()
        return proxyInfo.proxiesMap["GLOBAL"]?.all ?? []
    }

    static func updateAllowLan(allow: Bool) async -> Bool {
        let result = await req(
            "/configs",
            method: .PATCH,
            parameters: ["allow-lan": allow],
            encoding: .json
        )
        .validate()
        .response
        if let error = result.error {
            Logger.log("update allow lan failed: \(error.localizedDescription)", level: .error)
            return false
        }
        return result.httpResponse.map { (200..<300).contains($0.statusCode) } ?? false
    }

    static func updateProxyGroup(group: String, selectProxy: String) async -> Bool {
        let response = await req(
            "/proxies/\(group.encoded)",
            method: .PUT,
            parameters: ["name": selectProxy],
            encoding: .json
        )
        .response
        return response.httpResponse?.statusCode == 204
    }

    // The menu keeps its installed rows if an endpoint temporarily fails.
    // Other API consumers retain their existing best-effort behavior.
    static func requestProxyMenuSnapshot() async -> (proxies: ClashProxyResp, providersAvailable: Bool)? {
        async let proxyRequest = req("/proxies").validate().responseData
        async let providerRequest = req("/providers/proxies").response
        do {
            let data = try await proxyRequest
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let entries = root["proxies"] as? [String: Any] else { return nil }
            let proxies = ClashProxyResp(data)
            // A partially decoded response is not a reliable menu structure.
            guard proxies.proxiesMap.count == entries.count else { return nil }
            let response = await providerRequest
            let status = response.httpResponse?.statusCode ?? 0
            if (200..<300).contains(status),
               let data = response.data,
               let providers = try? ApiRequestTransport.makeJSONDecoder().decode(ClashProviderResp.self, from: data) {
                proxies.updateProvider(providers)
                return (proxies, true)
            }
            // Older remote cores may not implement this endpoint.
            if status == 404 || status == 405 {
                proxies.updateProvider(ClashProviderResp())
                return (proxies, true)
            }
            return (proxies, false)
        } catch {
            Logger.log("Failed to read proxy menu snapshot: \(error.localizedDescription)")
            return nil
        }
    }

    static func getMergedProxyData() async -> ClashProxyResp {
        async let provider = requestProxyProviderList()
        async let proxyInfo = requestProxyGroupList()

        let mergedProxyInfo = await proxyInfo
        mergedProxyInfo.updateProvider(await provider)
        return mergedProxyInfo
    }

    static func getMergedProxyDataForDashboard() async throws -> ClashProxyResp {
        async let provider = requestProxyProviderList()
        let data = try await req("/proxies").validate().responseData
        let proxyInfo = try ClashProxyResp(validating: data)
        let providerInfo = await provider
        try Task.checkCancellation()
        proxyInfo.updateProvider(providerInfo)
        return proxyInfo
    }

    static func getProxyDelay(proxyName: String) async -> Int {
        do {
            let data = try await req(
                "/proxies/\(proxyName.encoded)/delay",
                method: .GET,
                parameters: ["timeout": 2500, "url": Settings.benchMarkUrl]
            )
            .validate()
            .responseData
            return JSON(data)["delay"].intValue
        } catch {
            return 0
        }
    }

    static func getGroupDelay(groupName: String) async -> [String: Int] {
        do {
            return try await req(
                "/group/\(groupName.encoded)/delay",
                method: .GET,
                parameters: ["timeout": 2500, "url": Settings.benchMarkUrl]
            )
            .validate()
            .responseDecodable([String: Int].self)
        } catch {
            return [:]
        }
    }

    static func getRules() async -> [ClashRule] {
        do {
            let data = try await req("/rules")
                .validate()
                .responseData
            return ClashRuleResponse.fromData(data).rules ?? []
        } catch {
            return []
        }
    }

    static func healthCheck(proxy: ClashProviderName) async {
        Logger.log("HeathCheck for \(proxy) started")
        let response = await req("/providers/proxies/\(proxy.encoded)/healthcheck")
            .response
        if response.httpResponse?.statusCode == 204 {
            Logger.log("HeathCheck for \(proxy) finished")
        } else {
            Logger.log("HeathCheck for \(proxy) failed:\(response.httpResponse?.statusCode ?? -1)")
        }
    }
}

// MARK: - Connections

extension ApiRequest {
    static func getConnections() async -> [ClashConnectionBaseSnapShot.Connection] {
        do {
            let snapshot = try await req("/connections")
                .validate()
                .responseDecodable(ClashConnectionBaseSnapShot.self)
            return snapshot.connections
        } catch {
            assertionFailure()
            return []
        }
    }

    static func closeConnection(_ id: String) async {
            _ = try? await req("/connections/\(id)", method: .DELETE)
                .validate()
                .responseData
    }
	
	static func getConnectionsSnapshot() async -> DBConnectionSnapShot? {
		do {
			return try await req("/connections")
				.validate()
				.responseDecodable(DBConnectionSnapShot.self)
		} catch {
			return nil
		}
	}

	static func closeConnection(_ conn: ClashConnectionSnapShot.Connection) async {
            _ = try? await req("/connections/".appending(conn.id), method: .DELETE)
                .validate()
                .responseData
	}

	static func closeAllConnection() async {
            _ = try? await req("/connections", method: .DELETE)
                .validate()
                .responseData
	}
}

// MARK: - Meta

extension ApiRequest {
    static func updateAllProviders(for type: ProviderType) async -> Int {
        let providerNames: [String]

        if type == .proxy {
            let response = await requestProxyProviderList()
            providerNames = response.allProviders
                .filter { $0.value.vehicleType == .HTTP }
                .map(\.key)
        } else {
            let response = await requestRuleProviderList()
            providerNames = response.allProviders.map(\.key)
        }

        return await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for name in providerNames {
                group.addTask {
                    await !updateProvider(for: type, name: name)
                }
            }

            var failuresCount = 0
            for await didFail in group {
                if didFail {
                    failuresCount += 1
                }
            }
            return failuresCount
        }
    }

    static func updateProvider(for type: ProviderType, name: String) async -> Bool {
        let logTitle = "Update \(type.logString()) Provider"

        Logger.log("\(logTitle) \(name)")

        let response = await req("/providers/\(type.apiString())/\(name)", method: .PUT)
            .response
        let success = response.httpResponse?.statusCode == 204

        Logger.log("\(logTitle) \(name) \(success ? "success" : "failed")")
        return success
    }

    static func requestRuleProviderList() async -> ClashRuleProviderResp {
        do {
            return try await req("/providers/rules")
                .validate()
                .responseDecodable(ClashRuleProviderResp.self)
        } catch {
            Logger.log("Get Rule providers error \(error.localizedDescription)")
            return ClashRuleProviderResp()
        }
    }

    static func flushDNSCache() async {
        async let flushFakeipCache = flushFakeipCacheResult()
        async let flushDNSCache = flushDNSCacheResult()

        let flushFakeipCacheResult = await flushFakeipCache
        let flushDNSCacheResult = await flushDNSCache
        let info = (flushFakeipCacheResult && flushDNSCacheResult) ? "Success" : "Failed"

        await MainActor.run {
            UserNotificationCenter.shared.post(title: NSLocalizedString("Flush dns cache", comment: ""), info: info)
        }
    }

    @MainActor private static var geoUpdateRunning = false

    @MainActor
    static func updateGEO() async -> Bool {
        guard !geoUpdateRunning else { return false }
        geoUpdateRunning = true
        defer { geoUpdateRunning = false }

        Logger.log("Updating GEO databases")
        // This endpoint waits for the core to download and install the databases.
        let response = await req("/configs/geo", method: .POST, timeout: .minutes(2)).response
        let code = response.httpResponse?.statusCode
        let success = response.error == nil && code == 204
        if success {
            Logger.log("GEO databases updated")
        } else {
            Logger.log("GEO database update failed (status: \(code.map(String.init) ?? "none"))", level: .warning)
        }
        UserNotificationCenter.shared.post(
            title: NSLocalizedString("Update GEO Databases", comment: ""),
            info: success ? NSLocalizedString("Success", comment: "") : NSLocalizedString("fail", comment: "").capitalized,
            identifier: "geoDatabaseUpdate",
            notiOnly: success
        )
        return success
    }

    enum TunUpdateResult: Equatable {
        case confirmed
        case requestFailed
        case unconfirmed
        case mismatch(actual: Bool)
    }

    private struct TunStatus: Decodable {
        struct Tun: Decodable {
            let enable: Bool
        }
        let tun: Tun
    }

    static func updateTun(enable: Bool, requiresLocalCore: Bool, timeout: TimeAmount? = nil) async -> TunUpdateResult {
        Logger.log("update tun:\(enable)", level: .debug)
        do {
            _ = try await req(
                "/configs",
                method: .PATCH,
                parameters: ["tun": ["enable": enable]],
                encoding: .json,
                requiresLocalCore: requiresLocalCore,
                timeout: timeout
            )
            .validate()
            .responseData
        } catch {
            Logger.log("TUN update request failed: \(error.localizedDescription)", level: .warning)
            return .requestFailed
        }

        // Mihomo can return 204 even if creating the TUN interface failed.
        do {
            let config = try await req("/configs", requiresLocalCore: requiresLocalCore, timeout: .seconds(5))
                .validate()
                .responseDecodable(TunStatus.self)
            guard config.tun.enable == enable else {
                Logger.log("TUN state mismatch: requested \(enable), observed \(config.tun.enable)", level: .warning)
                return .mismatch(actual: config.tun.enable)
            }
            return .confirmed
        } catch {
            Logger.log("TUN status could not be verified: \(error.localizedDescription)", level: .warning)
            return .unconfirmed
        }
    }

    static func updateSniffing(enable: Bool) async {
        Logger.log("update sniffing:\(enable)", level: .debug)
        do {
            _ = try await req(
                "/configs",
                method: .PATCH,
                parameters: ["sniffing": enable],
                encoding: .json
            )
            .validate()
            .responseData
        } catch {
            Logger.log("update sniffing failed: \(error.localizedDescription)", level: .error)
        }
    }
    
    // MARK: - Providers

    struct AllProviders {
        var proxies = [String]()
        var rules = [String]()
    }

    static func requestExternalProviderNames() async -> AllProviders {
        async let proxyNamesTask: [String] = {
            do {
                let data = try await req("/providers/proxies")
                    .validate()
                    .responseData
                let json = JSON(data)
                return json["providers"].dictionaryValue
                    .filter { $0.value["vehicleType"] == "HTTP" }
                    .map(\.key)
            } catch {
                Logger.log(error.localizedDescription, level: .warning)
                return []
            }
        }()


        return AllProviders(proxies: await proxyNamesTask, rules: [])
    }

	/*
    enum ProviderType {
        case proxy
        case rule
    }
	 */

    static func resetFakeIpCache() async {
        let response = await req("/cache/fakeip/flush", method: .POST)
            .response
        Logger.log("flush fake ip: \(response.httpResponse?.statusCode ?? -1)")
    }
}

// MARK: - Stream Apis

extension ApiRequest {
	@MainActor
	func resetStreamApis() {
		ApiRequestStream.shared.resetStreamApis()
	}

	@MainActor
	func resetStreamApi(for type: ApiRequestStream.StreamType) {
		ApiRequestStream.shared.resetStreamApi(for: type)
	}

	@MainActor
	func prepareForTermination() {
		ApiRequestStream.shared.prepareForTermination()
	}
}
