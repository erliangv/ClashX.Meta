//
//  ProxyHealthCheckManager.swift
//  ClashX
//

import Cocoa
import RxCocoa
import RxSwift

@MainActor
final class ProxyHealthCheckManager {
    static let shared = ProxyHealthCheckManager()

    private var isSpeedTesting = false
    private var ipAddressChangeTask: Task<Void, Never>?

    private init() {}

    func healthCheck(proxy name: ClashProxyName) async {
        await ApiRequest.healthCheck(proxy: name)
    }

    func getGroupDelay(groupName: ClashProxyName) async -> [String: Int] {
        await ApiRequest.getGroupDelay(groupName: groupName)
    }

    func benchmarkGroup(
        _ plan: ProxyBenchmark.Plan,
        onResult: (String, Int) -> Void
    ) async {
        if plan.independent {
            await ProxyBenchmark.run(plan.names, test: { name in
                await ApiRequest.getProxyDelay(proxyName: name)
            }, onResult: onResult)
        } else {
            // Auto, provider and nested groups retain Mihomo's group semantics.
            let delays = await getGroupDelay(groupName: plan.groupName)
            guard !Task.isCancelled else { return }
            for name in plan.names {
                onResult(name, max(0, delays[name] ?? 0))
            }
        }
    }

    func healthCheckOnNetworkChange() async {
        let proxyResp = await ApiRequest.getMergedProxyData()
        let groups = proxyResp.proxyGroups.filter(\.type.isAutoGroup)
        var providers = Set<ClashProxyName>()

        groups.forEach { group in
            group.all?.compactMap {
                proxyResp.proxiesMap[$0]?.enclosingProvider?.name
            }.forEach {
                providers.insert($0)
            }
        }

        for group in groups {
            Logger.log("Start auto health check for group \(group.name)")
            await healthCheck(proxy: group.name)
        }

        for provider in providers {
            Logger.log("Start auto health check for provider \(provider)")
            await healthCheck(proxy: provider)
        }
    }

    func setupHealthCheckOnIPAddressChange(disposeBag _: DisposeBag) {
        guard ipAddressChangeTask == nil else { return }

        ipAddressChangeTask = Task { @MainActor in
            var previousIPAddress = NetworkChangeNotifier.getPrimaryIPAddress(allowIPV6: false)
            var debounceTask: Task<Void, Never>?

            defer {
                debounceTask?.cancel()
            }

            for await currentIPAddress in NetworkChangeNotifier.ipAddressStream(allowIPV6: false) {
                guard !Task.isCancelled else { return }
                guard let currentIPAddress, currentIPAddress != previousIPAddress else { continue }

                previousIPAddress = currentIPAddress
                debounceTask?.cancel()
                debounceTask = Task { @MainActor in
                    try? await Task.sleep(seconds: 5)
                    guard !Task.isCancelled else { return }
                    await ProxyHealthCheckManager.shared.healthCheckOnNetworkChange()
                }
            }
        }
    }

    func runSpeedTest() async {
        if isSpeedTesting {
            UserNotificationCenter.shared.postSpeedTestingNotice()
            return
        }

        UserNotificationCenter.shared.postSpeedTestBeginNotice()
        isSpeedTesting = true
        Logger.log("Manual benchmark (all) started")
        defer {
            UserNotificationCenter.shared.postSpeedTestFinishNotice()
            isSpeedTesting = false
        }

        let resp = await ApiRequest.getMergedProxyData()
        let providers = resp.enclosingProviderResp?.providers.keys.map { $0 } ?? []
        let nodes = resp.proxiesMap["GLOBAL"]?.all ?? []
        var responded = 0

        // nil denotes a provider health check, whose result is logged separately.
        await withTaskGroup(of: Bool?.self) { group in
            for name in providers {
                group.addTask {
                    await self.healthCheck(proxy: name)
                    return nil
                }
            }
            for proxy in nodes {
                group.addTask {
                    await ApiRequest.getProxyDelay(proxyName: proxy) > 0
                }
            }
            for await result in group where result == true {
                responded += 1
            }
        }
        let status = Task.isCancelled ? "cancelled" : "finished"
        Logger.log("Manual benchmark (all) \(status): \(responded)/\(nodes.count) node responses, \(providers.count) provider checks requested")
    }
}

// Bound the number of outstanding requests and report each result as it arrives.
@MainActor
enum ProxyBenchmark {
    struct Plan: Equatable {
        let groupName: String
        let names: [String]
        let independent: Bool

        init(_ group: ClashProxy) {
            groupName = group.name
            var seen = Set<String>()
            let allNames = group.all ?? []
            names = allNames.filter { seen.insert($0).inserted }
            let mode = group.speedtestAble
            independent = group.type == .select && !mode.isEmpty &&
                mode.count == allNames.count && mode.allSatisfy {
                    if case .proxy = $0 { return true }
                    return false
                }
        }
    }

    static func run(
        _ names: [String],
        test: @escaping @Sendable (String) async -> Int,
        onResult: (String, Int) -> Void
    ) async {
        var seen = Set<String>()
        var pending = names.filter { seen.insert($0).inserted }.makeIterator()

        await withTaskGroup(of: (String, Int).self) { group in
            for _ in 0..<3 {
                guard let name = pending.next(), !Task.isCancelled else { break }
                group.addTask { (name, await test(name)) }
            }

            while let (name, delay) = await group.next() {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    return
                }
                onResult(name, delay)
                if let next = pending.next() {
                    group.addTask { (next, await test(next)) }
                }
            }
        }
    }
}
