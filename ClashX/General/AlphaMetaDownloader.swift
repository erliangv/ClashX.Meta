//
//  AlphaMetaDownloader.swift
//  ClashX Meta
//
//  Copyright © 2023 west2online. All rights reserved.
//

import Cocoa
import Darwin
import CryptoKit
import AsyncHTTPClient
import SwiftyJSON

class AlphaMetaDownloader: NSObject {

	enum AlphaMetaError: Error, LocalizedError {
		case fetchReleaseInfoFailed
		case apiRateLimit
		case alphaCoreAssetNotFound
		case alreadyUpToDate
		case downloadCoreFailed
		case checksumsNotFound
		case downloadChecksumFailed
		case parseChecksumFailed
		case checksumFailed
		case verifyDownloadedCoreFailed
		case unknownError

		var errorDescription: String? {
			switch self {
			case .fetchReleaseInfoFailed:
				return "Fetch alpha release info failed"
			case .apiRateLimit:
				return "API rate limit"
			case .alphaCoreAssetNotFound:
				return "Alpha core asset not found"
			case .alreadyUpToDate:
				return "Already up to date"
			case .downloadCoreFailed:
				return "Download core failed"
			case .checksumsNotFound:
				return "Not found checksums.txt"
			case .downloadChecksumFailed:
				return "Download checksum failed"
			case .parseChecksumFailed:
				return "Parse checksum failed"
			case .checksumFailed:
				return "Checksum failed"
			case .verifyDownloadedCoreFailed:
				return "Verify downloaded core failed"
			case .unknownError:
				return "Unknown error"
			}
		}
	}

	struct ReleasesResp: Decodable {
		let assets: [Asset]
		struct Asset: Decodable {
			let name: String
			let downloadUrl: String
			let contentType: String
			let state: String

			enum CodingKeys: String, CodingKey {
				case name,
					 state,
					 downloadUrl = "browser_download_url",
					 contentType = "content_type"
			}
		}
	}

	static func assetName() -> String? {
		switch GetMachineHardwareName() {
		case "x86_64":
			return "amd64"
		case "arm64":
			return "arm64"
		default:
			return nil
		}
	}

	static func GetMachineHardwareName() -> String? {
		var sysInfo = utsname()
		let retVal = uname(&sysInfo)

		guard retVal == EXIT_SUCCESS else { return nil }

		let machineMirror = Mirror(reflecting: sysInfo.machine)
		let identifier = machineMirror.children.reduce("") { identifier, element in
			guard let value = element.value as? Int8, value != 0 else { return identifier }
			return identifier + String(UnicodeScalar(UInt8(value)))
		}
		return identifier
	}

	static func alphaAssets() async throws -> [ReleasesResp.Asset] {
        let url = "https://api.github.com/repos/MetaCubeX/mihomo/releases/tags/Prerelease-Alpha"
		let urlRequest = URLRequest(url: .init(string: url)!,
		                            cachePolicy: .reloadIgnoringCacheData)
		do {
			let (data, _) = try await URLSession.shared.data(for: urlRequest)
			if let msg = try? JSON(data: data)["message"].string {
				if msg.starts(with: "API rate limit") {
					throw AlphaMetaError.apiRateLimit
				}
			}
			return try JSONDecoder().decode(ReleasesResp.self, from: data).assets
		} catch {
			if case AlphaMetaError.apiRateLimit = error {
				throw error
			}
			throw AlphaMetaError.fetchReleaseInfoFailed
		}
	}
    
    static func alphaCoreAsset(_ assets: [ReleasesResp.Asset]) async throws -> ReleasesResp.Asset {
        guard let architecture = assetName(),
              let asset = selectAlphaCoreAsset(assets, architecture: architecture) else {
            throw AlphaMetaError.alphaCoreAssetNotFound
        }
        return asset
    }

    static func selectAlphaCoreAsset(_ assets: [ReleasesResp.Asset], architecture: String) -> ReleasesResp.Asset? {
        let builds: [String]
        switch architecture {
        case "amd64":
            // The plain amd64 build has historically targeted v3.
            // Prefer a baseline build when the release publishes one.
            builds = ["amd64-v1", "amd64-compatible", "amd64"]
        case "arm64":
            builds = ["arm64"]
        default:
            return nil
        }

        for build in builds {
            let prefix = "mihomo-darwin-\(build)-alpha-"
            if let asset = assets.first(where: {
                $0.state == "uploaded"
                    && $0.contentType == "application/gzip"
                    && $0.name.hasPrefix(prefix)
                    && $0.name.hasSuffix(".gz")
                    && $0.name.count > prefix.count + ".gz".count
            }) {
                return asset
            }
        }
        return nil
    }

    static func checksumString(_ assets: [ReleasesResp.Asset], asset: ReleasesResp.Asset) async throws -> String {
        guard let checksumsAsset = assets.first(where: { $0.name == "checksums.txt" }),
              let url = URL(string: checksumsAsset.downloadUrl) else {
            throw AlphaMetaError.checksumsNotFound
        }

        let data: Data
        do {
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringCacheData)
            let (downloaded, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw AlphaMetaError.downloadChecksumFailed
            }
            data = downloaded
        } catch {
            throw AlphaMetaError.downloadChecksumFailed
        }

        guard let manifest = String(data: data, encoding: .utf8),
              let checksum = checksum(for: asset.name, in: manifest) else {
            throw AlphaMetaError.parseChecksumFailed
        }
        return checksum
    }

    static func checksum(for filename: String, in manifest: String) -> String? {
        var matchingHash: String?
        for line in manifest.split(whereSeparator: \.isNewline) {
            let columns = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard columns.count == 2 else { continue }
            var name = columns[1].trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("*") { name.removeFirst() }
            if name.hasPrefix("./") { name.removeFirst(2) }
            guard name == filename else { continue }

            let digest = columns[0].lowercased()
            guard digest.utf8.count == 64,
                  digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  matchingHash == nil || matchingHash == digest else { return nil }
            matchingHash = digest
        }
        return matchingHash
    }

	static func checkVersion(_ asset: ReleasesResp.Asset) throws -> ReleasesResp.Asset {
		guard let path = Paths.alphaCorePath()?.path else {
			throw AlphaMetaError.unknownError
		}
		if let v = ClashProcess.verifyCoreFile(path),
		   asset.name.contains(v.version) {
			throw AlphaMetaError.alreadyUpToDate
		}
		return asset
	}

	static func downloadCore(_ asset: ReleasesResp.Asset) async throws -> Data {
		do {
            let resp = try await HTTPClient.shared.execute(.init(url: asset.downloadUrl), timeout: .minutes(1))
            return try await resp.body.collectData()
        } catch {
			throw AlphaMetaError.downloadCoreFailed
		}
	}

	    static func replaceCore(_ gzData: Data, checksum: String) throws -> String {
		let fm = FileManager.default
        
        guard SHA256.hash(data: gzData).compactMap({ String(format: "%02x", $0) }).joined() == checksum else {
			throw AlphaMetaError.checksumFailed
		}

		guard let helperURL = Paths.alphaCorePath() else {
			throw AlphaMetaError.unknownError
		}

        let directory = helperURL.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)

        // Stage on the same filesystem so renaming is atomic. Never unlink
        // the working core first, even if verification or installation fails.
        let stagedURL = directory.appendingPathComponent(".\(UUID().uuidString).newcore")
        defer { try? fm.removeItem(at: stagedURL) }
        try gzData.gunzipped().write(to: stagedURL, options: .withoutOverwriting)

        guard let version = ClashProcess.verifyCoreFile(stagedURL.path)?.version else {
            throw AlphaMetaError.verifyDownloadedCoreFailed
        }

        try stagedURL.withUnsafeFileSystemRepresentation { source in
            try helperURL.withUnsafeFileSystemRepresentation { destination in
                guard let source, let destination else { throw POSIXError(.EINVAL) }
                guard Darwin.rename(source, destination) == 0 else {
                    let code = errno
                    throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                }
            }
        }
		return version
	}
}
