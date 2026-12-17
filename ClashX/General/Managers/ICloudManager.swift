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
            Logger.log("\(error)")
            return nil
        }
    }

    func getConfigFilesList() -> [String] {
        guard let documentsURL = getDocumentsURL() else { return [] }
        return (try? ConfigManager.configNames(in: documentsURL)) ?? []
    }

    func ensureDefaultConfigIfNeeded(sampleConfigPath: String, defaultConfigPath: String) -> Bool {
        guard let documentsURL = getDocumentsURL() else {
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
                    Logger.log("Could not create the local default config: \(error)")
                }
            }
            return true
        } catch {
            Logger.log("Could not prepare the iCloud default config: \(error)")
            return false
        }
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
    private var metaQuery: NSMetadataQuery?
    private var enableMenuItem: NSMenuItem?
    private let fileSystem = ICloudFileSystem()
    private(set) var icloudAvailable = false {
        didSet { useICloudRelay.accept(userEnableiCloud && icloudAvailable) }
    }

    private var disposeBag = DisposeBag()

    let useICloudRelay = BehaviorRelay<Bool>(value: false)

    var userEnableiCloud: Bool = UserDefaults.standard.bool(forKey: "kUserEnableiCloud") {
        didSet {
            UserDefaults.standard.set(userEnableiCloud, forKey: "kUserEnableiCloud")
            useICloudRelay.accept(userEnableiCloud && icloudAvailable)
        }
    }

    func setup() {
        addNotification()
        useICloudRelay.distinctUntilChanged().filter { $0 }.subscribe {
            [weak self] _ in
            Task { @MainActor in
                await self?.checkiCloud()
            }
        }.disposed(by: disposeBag)

        icloudAvailable = isICloudAvailable()
        useICloudRelay.accept(userEnableiCloud && icloudAvailable)
    }

    func getConfigFilesList() async -> [String] {
        await fileSystem.getConfigFilesList()
    }

    @MainActor
    private func checkiCloud() async {
        guard let sampleConfigPath = Bundle.main.path(forResource: "sampleConfig", ofType: "yaml") else {
            return
        }

        guard await fileSystem.ensureDefaultConfigIfNeeded(sampleConfigPath: sampleConfigPath, defaultConfigPath: kDefaultConfigFilePath) else {
            self.icloudAvailable = false
            return
        }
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
        icloudAvailable = isICloudAvailable()
    }
}
