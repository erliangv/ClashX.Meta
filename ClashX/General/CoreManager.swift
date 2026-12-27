import SwiftUI
import CryptoKit

enum CoreSource: String, CaseIterable {
    case embedded = "bundled", stable, alpha

    static let key = "coreSource"
    // Older builds used "embedded" for both the bundled and updated stable core.
    static func migrateSelection() {
        let defaults = UserDefaults.standard
        let old = defaults.string(forKey: key)
        if old == "embedded" || old == "custom" {
            let updated = old == "embedded" && stable.installedVersion != nil
            defaults.set(updated ? stable.rawValue : embedded.rawValue, forKey: key)
        }
    }

    // Reset in the first updater removed its metadata but left the verified file.
    // Recover only the known official darwin-arm64 binary, never arbitrary imports.
    static func recoverStableCache() {
        #if arch(arm64)
        let hash = "ab7097e9c93227b6f60db8640b3a5057d87e6120ccaaced8f3a4f2381569618d"
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: stable.digestKey) == nil,
              let file = Paths.applicationSupportDirectory()?.appendingPathComponent("CustomCores/" + hash),
              let data = try? Data(contentsOf: file), digest(data) == hash else { return }
        defaults.set(hash, forKey: stable.digestKey)
        defaults.set("v1.19.36", forKey: stable.versionKey)
        #endif
    }

    static var selection: CoreSource {
        let defaults = UserDefaults.standard
        if let value = defaults.string(forKey: key) {
            return CoreSource(rawValue: value) ?? .embedded
        }
        return defaults.bool(forKey: "useAlphaCore") ? .alpha : .embedded
    }

    static var bundledVersion: String { Bundle.main.infoDictionary?["coreVersion"] as? String ?? "Mihomo" }
    var storageKey: String { self == .stable ? "embedded" : rawValue }
    var digestKey: String { storageKey + "CoreDigest" }
    var versionKey: String { storageKey + "CoreVersion" }
    var installedVersion: String? {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return nil }
        return UserDefaults.standard.string(forKey: versionKey)
    }

    @MainActor static func revert() {
        UserDefaults.standard.set(embedded.rawValue, forKey: key)
        UserNotificationCenter.shared.postNotificationAlert(
            title: String(localized: "Core Manager"),
            info: String(localized: "The selected core failed to load. Trying the built-in core."))
    }

    var title: String {
        switch self {
        case .embedded: return String(localized: "Bundled core")
        case .stable: return String(localized: "Stable release")
        case .alpha: return String(localized: "Alpha release")
        }
    }

    var url: URL? {
        guard self != .embedded else { return nil }
        if let hash = UserDefaults.standard.string(forKey: digestKey),
           hash.count == 64, hash.allSatisfy(\.isHexDigit) {
            return Paths.applicationSupportDirectory()?.appendingPathComponent("CustomCores/\(hash)")
        }
        return self == .alpha ? Paths.alphaCorePath() : nil
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    var verifiedURL: URL? {
        guard let url else { return nil }
        if UserDefaults.standard.string(forKey: digestKey) != nil {
            guard let data = try? Data(contentsOf: url), Self.digest(data) == url.lastPathComponent else { return nil }
        }
        return ClashProcess.verifyCoreFile(url.path) == nil ? nil : url
    }

    func install(_ binary: Data, expectedVersion: String? = nil) throws -> String {
        guard self != .embedded, let directory = Paths.applicationSupportDirectory()?.appendingPathComponent("CustomCores") else {
            throw CocoaError(.fileNoSuchFile)
        }
        // Only Darwin 64-bit Mach-O executables or universal binaries.
        let magic: [[UInt8]] = [
            [0xcf, 0xfa, 0xed, 0xfe], [0xca, 0xfe, 0xba, 0xbe], [0xca, 0xfe, 0xba, 0xbf]
        ]
        guard magic.contains(Array(binary.prefix(4))) else { throw CocoaError(.executableNotLoadable) }

        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let staged = directory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: staged) }
        try binary.write(to: staged, options: .withoutOverwriting)
        guard let version = ClashProcess.verifyCoreFile(staged.path)?.version,
              expectedVersion == nil || version == expectedVersion,
              try Data(contentsOf: staged) == binary else { throw CocoaError(.executableNotLoadable) }
        let hash = Self.digest(binary)
        let previous = url
        let destination = directory.appendingPathComponent(hash)
        guard rename(staged.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        UserDefaults.standard.set(hash, forKey: digestKey)
        UserDefaults.standard.set(version, forKey: versionKey)
        // Commit the new reference before retiring the old managed binary.
        if let previous, previous != destination,
           !Self.allCases.contains(where: { $0.url == previous }),
           UserDefaults.standard.string(forKey: "customCoreDigest") != previous.lastPathComponent {
            try? fm.removeItem(at: previous)
        }
        return version
    }

    enum Progress {
        case checking, downloading(Int, Int?), verifying, installing, switching
    }

    func update(version: String?, report: @MainActor (Progress) -> Void) async throws -> String {
        guard self != .embedded else { throw AlphaMetaDownloader.AlphaMetaError.alreadyUpToDate }
        let dl = AlphaMetaDownloader.self
        let release = try await dl.release(stable: self == .stable)
        let tag = self == .stable ? release.tagName : nil
        guard self != .stable || tag?.hasPrefix("v") == true,
              let arch = dl.assetName(),
              let asset = dl.selectCoreAsset(release.assets, architecture: arch, stableTag: tag) else {
            throw AlphaMetaDownloader.AlphaMetaError.alphaCoreAssetNotFound
        }
        let version = verifiedURL == nil ? nil : version
        if let version, let tag, version.compare(tag, options: .numeric) != .orderedAscending {
            throw AlphaMetaDownloader.AlphaMetaError.alreadyUpToDate
        }
        if self == .alpha, let version, asset.name.contains(version) {
            throw AlphaMetaDownloader.AlphaMetaError.alreadyUpToDate
        }
        let checksum = try await dl.checksumString(release.assets, asset: asset)
        let data = try await dl.downloadCore(asset) { report(.downloading($0, $1)) }
        await report(.verifying)
        let binary = try dl.verifiedBinary(data, checksum: checksum)
        await report(.installing)
        return try install(binary, expectedVersion: tag)
    }
}

@MainActor enum CoreManagerWindow {
    private static let window: NSWindow = {
        let window = NSWindow(contentViewController: NSHostingController(rootView: CoreManagerView()))
        window.title = String(localized: "Core Manager")
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }()

    static func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

private struct CoreManagerView: View {
    @AppStorage(CoreSource.key) private var selected = CoreSource.selection.rawValue
    @State private var versions: [CoreSource: String] = [
        .embedded: CoreSource.bundledVersion
    ]
    @State private var progress: CoreSource.Progress?
    @State private var notice = ""
    @State private var failed = false
    @State private var running = ConfigManager.shared.kernelState.isOperational

    private var active: CoreSource { CoreSource(rawValue: selected) ?? .embedded }

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "cpu")
                    .accessibilityHidden(true)
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Mihomo").font(.title2.weight(.semibold))
                    HStack(spacing: 6) {
                        Circle().fill(running ? Color.green : .secondary).frame(width: 7, height: 7)
                        Text(running ? String(localized: "Core running") : String(localized: "Core inactive"))
                        Text("·")
                        Text(active.title)
                        Text(versions[active] ?? "").monospacedDigit().lineLimit(1)
                    }.font(.callout).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                Spacer()
            }
            VStack(spacing: 0) {
                ForEach(CoreSource.allCases, id: \.self) { source in
                    if source != .embedded { Divider().padding(.leading, 46) }
                    row(source)
                }
            }
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
            .disabled(progress != nil)
            HStack(spacing: 8) { status }
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
        }
        .padding(20).frame(width: 490)
        .onReceive(NotificationCenter.default.publisher(for: .init("ClashKernelStateChanged"))) { _ in
            running = ConfigManager.shared.kernelState.isOperational
        }
        .task {
            await Task.detached { CoreSource.recoverStableCache() }.value
            refreshVersions()
            if CoreSource.alpha.url == Paths.alphaCorePath() {
                versions[.alpha] = await Task.detached {
                    Paths.alphaCorePath().flatMap { ClashProcess.verifyCoreFile($0.path)?.version }
                }.value
            }
        }
    }

    private func row(_ source: CoreSource) -> some View {
        let installed = versions[source] != nil
        return HStack(spacing: 10) {
            Image(systemName: source == active ? "checkmark.circle.fill" : "circle")
                .accessibilityHidden(true)
                .font(.system(size: 16))
                .foregroundStyle(source == active ? Color.accentColor : Color.secondary.opacity(0.4))
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 3) {
                Text(source.title).fontWeight(.medium)
                    .accessibilityAddTraits(source == active ? .isSelected : [])
                Text(versions[source] ?? String(localized: "Not installed"))
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if installed, let url = source.url {
                Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                    Image(systemName: "folder")
                }.buttonStyle(.borderless).help("Show in Finder")
            }
            if installed && source != active {
                Button("Use Core") {
                    if source == .alpha && !confirm(String(localized: "Alpha builds may be unstable. Switch to Alpha now?")) { return }
                    perform(.switching) { try await activate(source) }
                }
            }
            if source != .embedded {
                Button { update(source) } label: {
                    Text(installed ? String(localized: "Check Core Updates") : String(localized: "Download Core"))
                        .frame(minWidth: 76)
                }
            }
        }
        .padding(.horizontal, 14).frame(height: 62)
    }

    @ViewBuilder private var status: some View {
        if case let .downloading(bytes, total) = progress {
            VStack(spacing: 3) {
                HStack {
                    Text("Downloading core…")
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
                    if let total {
                        Text("/ " + ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file))
                        Text((Double(bytes) / Double(total)).formatted(.percent.precision(.fractionLength(0))))
                    }
                }.monospacedDigit().font(.caption)
                ProgressView(value: total.map { min(1, Double(bytes) / Double($0)) }).progressViewStyle(.linear)
            }
        } else if let progress {
            ProgressView().controlSize(.small)
            switch progress {
            case .checking: Text("Checking for core updates…")
            case .verifying: Text("Verifying core…")
            case .installing: Text("Installing core…")
            case .switching: Text("Switching core…")
            case .downloading: EmptyView()
            }
        } else {
            Text(notice.isEmpty ? String(localized: "Switching briefly interrupts connections.") : notice)
                .font(.callout).foregroundStyle(failed ? Color.red : .secondary)
                .multilineTextAlignment(.leading).lineLimit(2).help(notice)
        }
    }

    private func refreshVersions() {
        versions[.stable] = CoreSource.stable.installedVersion
        if let alpha = CoreSource.alpha.installedVersion { versions[.alpha] = alpha }
    }

    private func update(_ source: CoreSource) {
        perform(.checking) {
            let version = try await source.update(version: versions[source]) { progress = $0 }
            versions[source] = version
            if source == active { try await activate(source) }
            else { notice = String(localized: "Core installed. Choose Use to switch.") }
        }
    }

    private func activate(_ source: CoreSource) async throws {
        progress = .switching
        let target = source.url
        try await AppDelegate.shared.clashProcess.switchCore(to: source)
        failed = CoreSource.selection != source || source.url != target
        notice = failed ? String(localized: "Switch failed. Using the fallback core.") :
            String(localized: "Core switched successfully.")
    }

    private func confirm(_ message: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Continue"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func perform(_ stage: CoreSource.Progress, _ operation: @escaping @MainActor () async throws -> Void) {
        guard RemoteControlManager.selectConfig == nil else {
            failed = true
            notice = String(localized: "Select the local controller before reloading a local configuration.")
            return
        }
        progress = stage
        failed = false
        Task { @MainActor in
            defer { progress = nil; refreshVersions() }
            do { try await operation() }
            catch AlphaMetaDownloader.AlphaMetaError.alreadyUpToDate {
                notice = String(localized: "Core is up to date.")
            } catch {
                failed = true
                notice = error is StartMetaError ? String(localized: "Core startup failed. Check the logs.") : error.localizedDescription
            }
        }
    }
}
