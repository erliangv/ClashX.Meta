//
//  PrivilegedHelperManager.swift
//  ClashX
//
//  Created by yicheng on 2020/4/21.
//  Copyright © 2020 west2online. All rights reserved.
//

import AppKit
import RxCocoa
import RxSwift
import ServiceManagement

final class PrivilegedHelperManager {
	// MARK: Types

    enum AsyncHelperError: LocalizedError {
        case unavailable
        case transport(Error)
        case remote(String)
        case codec(Error)
        case timedOut

        var errorDescription: String? {
            switch self {
            case .unavailable:
                return "The privileged helper is unavailable."
            case let .transport(error):
                return error.localizedDescription
            case let .remote(message):
                return message
            case let .codec(error):
                return error.localizedDescription
            case .timedOut:
                return "The privileged helper request timed out."
            }
        }
    }

    private final class RequestCompletion<Response>: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<Response, Error>?
        private var continuation: CheckedContinuation<Response, Error>?
        private var timeoutTask: Task<Void, Never>?

        // Cancellation can win before the continuation is installed.
        func register(_ continuation: CheckedContinuation<Response, Error>) -> Bool {
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
                return false
            }
            self.continuation = continuation
            lock.unlock()
            return true
        }

        func registerTimeout(_ task: Task<Void, Never>) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard result == nil else {
                task.cancel()
                return false
            }
            timeoutTask = task
            return true
        }

        func finish(_ result: Result<Response, Error>) {
            lock.lock()
            guard self.result == nil else {
                lock.unlock()
                return
            }
            self.result = result
            let continuation = self.continuation
            self.continuation = nil
            let timeout = timeoutTask
            timeoutTask = nil
            lock.unlock()
            timeout?.cancel()
            continuation?.resume(with: result)
        }
    }

    private static func awaitReply<Response>(
        timeout: TimeInterval,
        send: (@escaping (Result<Response, Error>) -> Void) -> Void
    ) async throws -> Response {
        let completion = RequestCompletion<Response>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard completion.register(continuation) else { return }
                let timeoutTask = Task {
                    do {
                        try await Task.sleep(seconds: timeout)
                    } catch {
                        return
                    }
                    completion.finish(.failure(AsyncHelperError.timedOut))
                }
                guard completion.registerTimeout(timeoutTask) else { return }
                send(completion.finish)
            }
        } onCancel: {
            completion.finish(.failure(CancellationError()))
        }
    }

    let isHelperCheckFinishedRelay = BehaviorRelay<Bool>(value: false)

    private var cancelInstallCheck = false
    @MainActor private var installCheckRunning = false
    private let useLegacyInstall = true
    private let connectionLock = NSLock()
    private var connection: NSXPCConnection?
    private let requestTimeout: TimeInterval = 15

    static let machServiceName = "com.metacubex.ClashX.ProxyConfigHelper"
    static let shared = PrivilegedHelperManager()

    enum HelperStatus: Equatable {
        case installed
        case noFound
        case needUpdate
        case invalidBundle
        case unreachable
    }

	// MARK: Public API

    func request<Message: ProxyConfigHelperXPCMessage>(_ message: Message, timeout: TimeInterval? = nil) async throws -> Message.Response {
        try await performAsyncRequest(message, timeout: timeout)
    }

    func request<Message>(_ message: Message) async throws where Message: ProxyConfigHelperXPCMessage, Message.Response == ProxyConfigHelperExplicitSuccess {
        _ = try await performAsyncRequest(message) as ProxyConfigHelperExplicitSuccess
    }

    @MainActor
    func checkInstall() async {
        guard !cancelInstallCheck, !installCheckRunning else { return }
        installCheckRunning = true
        defer { installCheckRunning = false }

        Logger.log("checkInstall", level: .debug)
        let status = await getHelperStatus()
        Logger.log("check result: \(status)", level: .debug)

        switch status {
        case .installed:
            isHelperCheckFinishedRelay.accept(true)
            return
        case .invalidBundle:
            showInvalidHelperBundle()
            return
        case .noFound, .unreachable:
            if await openHelperApprovalSettingsIfNeeded() { return }
        case .needUpdate:
            break
        }

        // At most one attempt per check. Never re-enter the install alert
        // after authorization was canceled or the helper stayed unavailable.
        guard await notifyInstall(status: status) else { return }
        switch await getHelperStatus() {
        case .installed:
            isHelperCheckFinishedRelay.accept(true)
        case .invalidBundle:
            showInvalidHelperBundle()
        case .unreachable:
            if !(await openHelperApprovalSettingsIfNeeded()) {
                NSAlert.alert(with: NSLocalizedString(
                    "The installed privileged helper still cannot be reached. Check the log for details.",
                    comment: ""
                ))
            }
        case .noFound, .needUpdate:
            if !(await openHelperApprovalSettingsIfNeeded()) {
                NSAlert.alert(with: AsyncHelperError.unavailable.localizedDescription)
            }
        }

    }

    @MainActor
    private func showInvalidHelperBundle() {
        NSAlert.alert(with: NSLocalizedString(
            "The privileged helper is missing from this copy of ClashX Meta. Replace the app with a complete copy and reopen it.",
            comment: ""
        ))
    }

	// MARK: Connection

    private func installHelperDaemon() -> DaemonInstallResult {
        Logger.log("installHelperDaemon", level: .info)

        defer {
            resetHelper(invalidate: true)
        }

        var authRef: AuthorizationRef?
        var authStatus = AuthorizationCreate(nil, nil, [], &authRef)

        guard authStatus == errAuthorizationSuccess, authRef != nil else {
            Logger.log("Authorization failed: \(authStatus)", level: .error)
            return .authorizationFail
        }

        var authItem = AuthorizationItem(name: (kSMRightBlessPrivilegedHelper as NSString).utf8String!, valueLength: 0, value: nil, flags: 0)
        var authRights = withUnsafeMutablePointer(to: &authItem) { pointer in
            AuthorizationRights(count: 1, items: pointer)
        }
        let flags: AuthorizationFlags = [[], .interactionAllowed, .extendRights, .preAuthorize]
        authStatus = AuthorizationCreate(&authRights, nil, flags, &authRef)
        defer {
            if let ref = authRef {
                AuthorizationFree(ref, [])
            }
        }

        guard authStatus == errAuthorizationSuccess else {
            Logger.log("Couldn't obtain admin privileges: \(authStatus)", level: .error)
            return .getAdminFail
        }

        var error: Unmanaged<CFError>?
        if SMJobBless(kSMDomainSystemLaunchd, PrivilegedHelperManager.machServiceName as CFString, authRef, &error) == false {
            let blessError = error?.takeRetainedValue() as NSError?
            let code = blessError?.code ?? kSMErrorInternalFailure
            Logger.log("Bless Error: \(code)", level: .error)
            return .blessError(code)
        }

        Logger.log("\(PrivilegedHelperManager.machServiceName) installed successfully", level: .info)
        return .success
    }

    private func configuredConnection() -> NSXPCConnection {
        let connection = NSXPCConnection(machServiceName: PrivilegedHelperManager.machServiceName,
                                         options: NSXPCConnection.Options.privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: ProxyConfigRemoteProcessProtocol.self)
        return connection
    }

    func resetHelper(invalidate: Bool, matching expected: NSXPCConnection? = nil) {
        connectionLock.lock()
        if let expected, connection !== expected {
            connectionLock.unlock()
            return
        }
        let previous = connection
        connection = nil
        connectionLock.unlock()

        if invalidate {
            previous?.invalidationHandler = nil
            previous?.interruptionHandler = nil
            previous?.invalidate()
        }
    }

    private func helperConnection() -> NSXPCConnection {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        if let connection { return connection }

        let connection = configuredConnection()
        connection.invalidationHandler = { [weak self, weak connection] in
            Logger.log("XPC Connection Invalidated")
            guard let connection else { return }
            self?.resetHelper(invalidate: false, matching: connection)
        }
        connection.interruptionHandler = { [weak self, weak connection] in
            Logger.log("XPC Connection Interrupted")
            guard let connection else { return }
            self?.resetHelper(invalidate: true, matching: connection)
        }

        self.connection = connection
        connection.resume()
        return connection
    }

    private func performAsyncRequest<Message: ProxyConfigHelperXPCMessage>(_ message: Message, timeout: TimeInterval? = nil) async throws -> Message.Response {
        try Task.checkCancellation()
        let requestData: Data
        do {
            requestData = try ProxyConfigHelperXPCCodec.encodeRequest(message)
        } catch {
            throw AsyncHelperError.codec(error)
        }

        return try await Self.awaitReply(timeout: timeout ?? requestTimeout) { finish in
            let connection = helperConnection()
            // Use a fresh proxy for this invocation. Transport errors complete
            // only this request; connection interruption/invalidation manages
            // the shared connection independently.
            guard let helper = connection.remoteObjectProxyWithErrorHandler({ error in
                finish(.failure(AsyncHelperError.transport(error)))
            }) as? ProxyConfigRemoteProcessProtocol else {
                finish(.failure(AsyncHelperError.unavailable))
                return
            }

            helper.sendRequest(requestData) { responseData, errorMessage in
                if let errorMessage {
                    finish(.failure(AsyncHelperError.remote(errorMessage as String)))
                    return
                }

                guard let responseData else {
                    finish(.failure(AsyncHelperError.unavailable))
                    return
                }

                do {
                    finish(.success(try ProxyConfigHelperXPCCodec.decodeResponse(responseData, as: Message.self)))
                } catch {
                    finish(.failure(AsyncHelperError.codec(error)))
                }
            }
        }
    }

	// MARK: Install Status

    @MainActor
    private func getHelperStatus() async -> HelperStatus {
        let bundledInfo = CFBundleCopyInfoDictionaryForURL(helperBundleURL() as CFURL) as? [String: Any]
        let installedURL = helperInstalledURL()
        let installedFileExists = FileManager.default.fileExists(atPath: installedURL.path)
        let installedInfo = installedFileExists
            ? CFBundleCopyInfoDictionaryForURL(installedURL as CFURL) as? [String: Any]
            : nil

        return await Self.evaluateHelperStatus(
            bundledInfo: bundledInfo,
            installedFileExists: installedFileExists,
            installedInfo: installedInfo
        ) {
            // The request owns the timeout. A second timer can report a timeout
            // after its sleep was cancelled by a successful response.
            try await request(ProxyConfigHelperMessages.GetVersion(), timeout: requestTimeout)
        }
    }

    @MainActor
    static func evaluateHelperStatus(
        bundledInfo: [String: Any]?,
        installedFileExists: Bool,
        installedInfo: [String: Any]?,
        probe: () async throws -> String
    ) async -> HelperStatus {
        guard let bundledVersion = metadataVersion("CFBundleShortVersionString", in: bundledInfo) else {
            Logger.log("Bundled privileged helper missing or invalid", level: .error)
            return .invalidBundle
        }
        guard installedFileExists else { return .noFound }

        if let installedVersion = metadataVersion("CFBundleShortVersionString", in: installedInfo),
           installedVersion != bundledVersion {
            Logger.log("Installed helper version \(installedVersion) differs from bundled version \(bundledVersion)", level: .debug)
            return .needUpdate
        }

        if let bundledBuild = metadataVersion("CFBundleVersion", in: bundledInfo),
           let installedBuild = metadataVersion("CFBundleVersion", in: installedInfo),
           installedBuild != bundledBuild {
            Logger.log("Installed helper build \(installedBuild) differs from bundled build \(bundledBuild)", level: .debug)
            return .needUpdate
        }

        // Unknown on-disk build metadata is not a confirmed mismatch. Older
        // binaries may still respond correctly to the existing version request.
        do {
            let reportedVersion = try await probe()
            guard !reportedVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                Logger.log("Installed helper returned an empty version", level: .warning)
                return .unreachable
            }
            Logger.log("Helper reports version \(reportedVersion); requires \(bundledVersion)", level: .debug)
            return reportedVersion == bundledVersion ? .installed : .needUpdate
        } catch {
            Logger.log("Could not verify installed helper: \(error.localizedDescription)", level: .warning)
            return .unreachable
        }
    }

    private static func metadataVersion(_ key: String, in info: [String: Any]?) -> String? {
        guard let value = info?[key] as? String else { return nil }
        let version = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return version.isEmpty ? nil : version
    }

    @MainActor
    private func openHelperApprovalSettingsIfNeeded() async -> Bool {
        guard #available(macOS 13, *) else { return false }

        let status = SMAppService.statusForLegacyPlist(at: launchDaemonPlistURL())
        guard status == .requiresApproval else { return false }

        let alert = NSAlert()
        let notice = NSLocalizedString("ClashX use a daemon helper to setup your system proxy. Please enable ClashX in the Login Items under the Allow in the Background section and relaunch the app", comment: "")
        let addition = NSLocalizedString("If you can not find ClashX in the settings, you can try reset daemon", comment: "")
        alert.messageText = notice + "\n" + addition
        alert.addButton(withTitle: NSLocalizedString("Open System Login Item Setting", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Reset Daemon", comment: ""))
        if alert.runModal() == .alertFirstButtonReturn {
            SMAppService.openSystemSettingsLoginItems()
            return true
        }
        await removeInstallHelper()
        return false
    }

    private func helperBundleURL() -> URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchServices/" + PrivilegedHelperManager.machServiceName)
    }
    
    private func helperInstalledURL() -> URL {
        URL(fileURLWithPath: "/Library/PrivilegedHelperTools/\(PrivilegedHelperManager.machServiceName)")
    }

    private func launchDaemonPlistURL() -> URL {
        URL(fileURLWithPath: "/Library/LaunchDaemons/\(PrivilegedHelperManager.machServiceName).plist")
    }
}

extension PrivilegedHelperManager {
	// MARK: Install Flow

    @MainActor
    private func notifyInstall(status: HelperStatus) async -> Bool {
        guard showInstallHelperAlert(status: status) else { exit(0) }
        guard !cancelInstallCheck else { return false }

        if useLegacyInstall {
            return await legacyInstallHelper()
        }

        let result = installHelperDaemon()
        if case .success = result { return true }
        result.alertAction()
        NSAlert.alert(with: result.alertContent)
        return false
    }

    private func showInstallHelperAlert(status: HelperStatus) -> Bool {
        let alert = NSAlert()
        if status == .unreachable {
            alert.messageText = NSLocalizedString(
                "ClashX Meta cannot contact the installed privileged helper. You can repair it with administrator privileges.",
                comment: ""
            )
        } else {
            alert.messageText = NSLocalizedString("ClashX needs to install/update a helper tool with administrator privileges, otherwise ClashX won't be able to configure system proxy.", comment: "")
        }
        alert.alertStyle = .warning
        if useLegacyInstall {
            alert.addButton(withTitle: NSLocalizedString("Legacy Install", comment: ""))
        } else {
            alert.addButton(withTitle: NSLocalizedString("Install", comment: ""))
        }
        alert.addButton(withTitle: NSLocalizedString("Quit", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return true
        case .alertThirdButtonReturn:
            cancelInstallCheck = true
            isHelperCheckFinishedRelay.accept(true)
            Logger.log("cancelInstallCheck = true", level: .error)
            return true
        default:
            return false
        }
    }
}

private enum DaemonInstallResult {
    case success
    case authorizationFail
    case getAdminFail
    case blessError(Int)

    var alertContent: String {
        switch self {
        case .success:
            return ""
        case .authorizationFail:
            return "Failed to create authorization!"
        case .getAdminFail:
            return "Failed to get admin authorization!"
        case let .blessError(code):
            switch code {
            case kSMErrorInternalFailure:
                return "blessError: kSMErrorInternalFailure"
            case kSMErrorInvalidSignature:
                return "blessError: kSMErrorInvalidSignature"
            case kSMErrorAuthorizationFailure:
                return "blessError: kSMErrorAuthorizationFailure"
            case kSMErrorToolNotValid:
                return "blessError: kSMErrorToolNotValid"
            case kSMErrorJobNotFound:
                return "blessError: kSMErrorJobNotFound"
            case kSMErrorServiceUnavailable:
                return "blessError: kSMErrorServiceUnavailable"
            case kSMErrorJobMustBeEnabled:
                return "ClashX Helper is disabled by other process. Please run \"sudo launchctl enable system/\(PrivilegedHelperManager.machServiceName)\" in your terminal. The command has been copied to your pasteboard"
            case kSMErrorInvalidPlist:
                return "blessError: kSMErrorInvalidPlist"
            default:
                return "bless unknown error:\(code)"
            }
        }
    }

    func alertAction() {
        switch self {
        case let .blessError(code):
            switch code {
            case kSMErrorJobMustBeEnabled:
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("sudo launchctl enable system/\(PrivilegedHelperManager.machServiceName)", forType: .string)
            default:
                break
            }
        default:
            break
        }
    }
}
