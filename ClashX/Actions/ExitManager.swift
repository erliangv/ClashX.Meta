//
//  ExitManager.swift
//  ClashX
//
//  Copyright © 2024 west2online. All rights reserved.
//

import AppKit
import Foundation
import RxSwift


@MainActor
final class ExitManager {
    static let shared = ExitManager()

    enum QuitDecision {
        case terminateNow
        case cancel
    }

    enum QuitState {
        case idle
        case cleaning
        case done
    }

    private let normalTimeout: TimeInterval = 5
    private let forceTimeout: TimeInterval = 2

    private(set) var quitState: QuitState = .idle
    private var forceQuitPending = false

    // MARK: - External API

    func requestQuit(force: Bool) {
        forceQuitPending = force
        DispatchQueue.main.async {
            NSApp.terminate(nil)
        }
    }
    
    func handleShouldTerminate() async -> QuitDecision {
        guard quitState == .idle else {
            return .cancel
        }
        quitState = .cleaning

        let shouldForce = forceQuitPending
        forceQuitPending = false

        if !shouldForce {
            guard confirmAction() else {
                quitState = .idle
                return .cancel
            }
        }

        ApiRequest.shared.prepareForTermination()

        let shouldCleanProxy = needsProxyCleanup()

        async let stopTask = stopMetaAndDisableTun(timeout: shouldForce ? forceTimeout : normalTimeout)

        removeTempFiles()

        guard shouldCleanProxy else {
            _ = await stopTask
            Logger.log("ClashX quit without clean waiting")
            quitState = .done
            return .terminateNow
        }

        Logger.log("ClashX quit need clean proxy setting")
        prepareForTerminationWait()

        _ = await stopTask
        Logger.log("ClashX quit wait for clean up")

        let finished = await performProxyCleanup(timeout: shouldForce ? forceTimeout : normalTimeout)
        if finished {
            Logger.log("ClashX quit after clean up finish")
        } else {
            Logger.log("ClashX quit after clean up timeout")
        }

        quitState = .done
        return .terminateNow
    }

    @MainActor
    func handleWillTerminate() async {
        UserDefaults.standard.set(0, forKey: "launch_fail_times")
        Logger.log("ClashX will terminate")
        ApiRequest.shared.prepareForTermination()
    }

    // MARK: - Private

    @MainActor
    private func confirmAction() -> Bool {
        if NSApp.activationPolicy() == .regular {
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("Quit ClashX?", comment: "")
            alert.informativeText = NSLocalizedString("The active connections will be interrupted.", comment: "")
            alert.alertStyle = .informational
            alert.addButton(withTitle: NSLocalizedString("Quit", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
            return alert.runModal() == .alertFirstButtonReturn
        }
        return true
    }

    private func stopMetaAndDisableTun(timeout: TimeInterval) async {
        let finished = await Self.waitForCleanup(timeout: timeout) {
            // The system DNS restore must be requested even if stopping the
            // engine stalls past the exit deadline.
            async let stopCore: Void = {
                // Freeze pending startup before sending stop, but keep this
                // wait inside the exit deadline.
                await AppDelegate.shared.clashProcess.prepareForTermination()
                do {
                    try await PrivilegedHelperManager.shared.request(ProxyConfigHelperMessages.StopMeta())
                } catch {
                    Logger.log("Could not confirm core shutdown: \(error.localizedDescription)", level: .warning)
                }
            }()
            async let restoreDNS: Void = ProxyManager.shared.disableTunForTermination()
            _ = await (stopCore, restoreDNS)
        }
        if !finished {
            Logger.log("Timed out waiting for core shutdown and TUN cleanup", level: .warning)
        }
    }

    private func removeTempFiles() {
        try? FileManager.default.removeItem(atPath: Paths.cacheConfigs())
        try? FileManager.default.removeItem(atPath: Paths.localConfigPath(for: kSafeConfigName))
    }

    private func needsProxyCleanup() -> Bool {
        ProxyManager.shared.runtimeState.systemProxyActive ||
            NetworkChangeNotifier.isCurrentSystemSetToClash(looser: true) ||
            NetworkChangeNotifier.hasInterfaceProxySetToClash()
    }

    private func prepareForTerminationWait() {
        if let statusItem = AppDelegate.shared.statusItem, statusItem.menu != nil {
            statusItem.menu = nil
        }
        AppDelegate.shared.disposeBag = DisposeBag()
    }

    private func performProxyCleanup(timeout: TimeInterval) async -> Bool {
        await Self.waitForCleanup(timeout: timeout) {
            await ProxyManager.shared.restoreOwnedProxiesForTermination()
        }
    }

    private static func waitForCleanup(
        timeout: TimeInterval,
        cleanup: @escaping @MainActor () async -> Void
    ) async -> Bool {
        // A task group waits for cancelled children at scope exit. The helper request
        // can outlive cancellation, so this race must not join the cleanup task.
        let (results, completion) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
        Task {
            await cleanup()
            completion.yield(true)
        }
        let timeoutTask = Task {
            do {
                try await Task.sleep(seconds: timeout)
                completion.yield(false)
            } catch {
                // Cleanup already returned; do not publish a timeout.
            }
        }
        defer {
            timeoutTask.cancel()
            completion.finish()
        }
        var iterator = results.makeAsyncIterator()
        return await iterator.next() ?? false
    }
}
