//
//  ICloudManager.swift
//  ClashX
//
//  Created by yicheng on 2020/5/10.
//  Copyright © 2020 west2online. All rights reserved.
//

import Cocoa
import RxCocoa
import RxSwift

private actor ICloudFileSystem {
    func getDocumentsURL() -> URL? {
        guard let containerURL = FileManager.default.url(forUbiquityContainerIdentifier: nil) else {
            return nil
        }

        let documentsURL = containerURL.appendingPathComponent("Documents", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: documentsURL, withIntermediateDirectories: true, attributes: nil)
            return documentsURL
        } catch {
            logFileError(error, stage: "prepare Documents folder")
            return nil
        }
    }

    func getConfigFilesList() -> [String] {
        guard let documentsURL = getDocumentsURL() else { return [] }
        return (try? ConfigManager.configNames(in: documentsURL)) ?? []
    }

    func ensureDefaultConfigIfNeeded(sampleConfigPath: String, defaultConfigPath: String) -> Bool {
        guard !Task.isCancelled, let documentsURL = getDocumentsURL(), !Task.isCancelled else {
            return false
        }

        do {
            let seeded = try ICloudConfigBootstrap.seedIfNeeded(
                in: documentsURL,
                sample: URL(fileURLWithPath: sampleConfigPath)
            )
            if seeded, !FileManager.default.fileExists(atPath: defaultConfigPath) {
                do {
                    try FileManager.default.copyItem(atPath: sampleConfigPath, toPath: defaultConfigPath)
                } catch let error as CocoaError where error.code == .fileWriteFileExists {
                    // Another startup task already created the local fallback.
                } catch {
                    // The local fallback is independent of cloud availability.
                    logFileError(error, stage: "create local fallback")
                }
            }
            return true
        } catch {
            logFileError(error, stage: "prepare cloud default configuration")
            return false
        }
    }

    private func logFileError(_ error: Error, stage: String) {
        let failure = error as NSError
        // Cocoa errors can carry user paths in their description and userInfo.
        Logger.log("iCloud configuration: \(stage) failed (\(failure.domain) \(failure.code))", level: .warning)
    }
}

private enum ICloudConfigBootstrap {
    /// Do not seed over an existing profile or a not-yet-downloaded iCloud placeholder.
    /// Only ignore known directory metadata, not arbitrary hidden files.
    static func seedIfNeeded(in documents: URL, sample: URL) throws -> Bool {
        let files = try FileManager.default.contentsOfDirectory(atPath: documents.path)
        guard files.allSatisfy({ $0 == ".DS_Store" }) else { return false }

        let destination = documents.appendingPathComponent("config.yaml")
        do {
            try FileManager.default.copyItem(at: sample, to: destination)
            return true
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            // Sync may have populated the path since enumeration. Never overwrite it.
            guard try destination.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw error
            }
            return false
        }
    }
}

class ICloudManager {
    static let shared = ICloudManager()
    private let fileSystem = ICloudFileSystem()
    @MainActor private var validationTask: Task<Void, Never>?
    @MainActor private(set) var icloudAvailable = false {
        didSet { publishAvailability() }
    }

    let useICloudRelay = BehaviorRelay<Bool>(value: false)

    @MainActor
    var userEnableiCloud: Bool = UserDefaults.standard.bool(forKey: "kUserEnableiCloud") {
        didSet {
            UserDefaults.standard.set(userEnableiCloud, forKey: "kUserEnableiCloud")
            refreshAvailability()
        }
    }

    @MainActor
    func setup() {
        addNotification()
        refreshAvailability()
    }

    @MainActor
    private func publishAvailability() {
        let enabled = userEnableiCloud && icloudAvailable
        if useICloudRelay.value != enabled {
            useICloudRelay.accept(enabled)
        }
    }

    @MainActor
    private func refreshAvailability() {
        // The result from an earlier toggle or account must not change the current state.
        validationTask?.cancel()
        validationTask = nil
        icloudAvailable = isICloudAvailable()
        guard userEnableiCloud, icloudAvailable else { return }
        validationTask = Task { [weak self] in
            await self?.checkiCloud()
        }
    }

    func getConfigFilesList() async -> [String] {
        await fileSystem.getConfigFilesList()
    }

    @MainActor
    private func checkiCloud() async {
        guard !Task.isCancelled,
              let sampleConfigPath = Bundle.main.path(forResource: "sampleConfig", ofType: "yaml") else {
            return
        }

        let prepared = await fileSystem.ensureDefaultConfigIfNeeded(
            sampleConfigPath: sampleConfigPath, defaultConfigPath: kDefaultConfigFilePath
        )
        guard !Task.isCancelled else { return }
        if !prepared { icloudAvailable = false }
    }

    private func isICloudAvailable() -> Bool {
        return FileManager.default.ubiquityIdentityToken != nil
    }

    func getUrl() async -> URL? {
        await fileSystem.getDocumentsURL()
    }

    private func addNotification() {
        NotificationCenter.default.addObserver(self, selector: #selector(iCloudAccountAvailabilityChanged), name: NSNotification.Name.NSUbiquityIdentityDidChange, object: nil)
    }

    @objc func iCloudAccountAvailabilityChanged() {
        Task { @MainActor [weak self] in
            self?.refreshAvailability()
        }
    }
}
