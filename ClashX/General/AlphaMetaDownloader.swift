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

        var errorDescription: String? {
            switch self {
            case .fetchReleaseInfoFailed: return String(localized: "Could not fetch core releases.")
            case .apiRateLimit: return String(localized: "GitHub rate limit reached.")
            case .alphaCoreAssetNotFound: return String(localized: "No compatible core found.")
            case .alreadyUpToDate: return String(localized: "Core is up to date.")
            case .downloadCoreFailed: return String(localized: "Core download failed.")
            case .checksumsNotFound, .downloadChecksumFailed, .parseChecksumFailed, .checksumFailed:
                return String(localized: "Core verification failed.")
            }
        }
	}

	struct ReleasesResp: Decodable {
		let assets: [Asset]
        let tagName: String?
        enum CodingKeys: String, CodingKey {
            case assets
            case tagName = "tag_name"
        }
		struct Asset: Decodable {
			let name: String
			let downloadUrl: String
			let contentType: String
			let state: String
            let size: Int?
            let digest: String?

			enum CodingKeys: String, CodingKey {
				case name,
                     size, digest,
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

    private static let releases = "https://github.com/MetaCubeX/mihomo/releases"

    static func release(stable: Bool) async throws -> ReleasesResp {
        do {
            return try await publicRelease(stable: stable)
        } catch {
            try Task.checkCancellation()
            return try await apiRelease(stable: stable)
        }
    }

    static func publicRelease(stable: Bool) async throws -> ReleasesResp {
        var tag = "Prerelease-Alpha"
        if stable {
            var latest = URLRequest(url: URL(string: releases + "/latest")!,
                                    cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            latest.httpMethod = "HEAD"
            let (_, response) = try await URLSession.shared.data(for: latest)
            guard let final = response.url, final.scheme == "https", final.host == "github.com",
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  final.path == "/MetaCubeX/mihomo/releases/tag/" + final.lastPathComponent,
                  final.lastPathComponent.wholeMatch(of: #/v[0-9]+\.[0-9]+\.[0-9]+/#) != nil else {
                throw AlphaMetaError.fetchReleaseInfoFailed
            }
            tag = final.lastPathComponent
        }
        let request = URLRequest(url: URL(string: releases + "/expanded_assets/" + tag)!,
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard response.url == request.url, (response as? HTTPURLResponse)?.statusCode == 200,
              let html = String(data: data, encoding: .utf8), let architecture = assetName() else {
            throw AlphaMetaError.fetchReleaseInfoFailed
        }
        let assets = publicAssets(html, tag: tag)
        guard selectCoreAsset(assets, architecture: architecture, stableTag: stable ? tag : nil) != nil else {
            throw AlphaMetaError.alphaCoreAssetNotFound
        }
        return ReleasesResp(assets: assets, tagName: tag)
    }

    static func publicAssets(_ html: String, tag: String) -> [ReleasesResp.Asset] {
        // GitHub labels each digest with its filename. Never pair a link with
        // the next digest on the page or accept a download host from the HTML.
        let pattern = #/<clipboard-copy\b[^>]*aria-label="Copy to clipboard digest for (mihomo-darwin-[A-Za-z0-9._-]+\.gz)"[^>]*\svalue="(sha256:[0-9a-fA-F]{64})"/#
        return html.matches(of: pattern).compactMap { match in
            let name = String(match.1)
            let path = "/download/\(tag)/\(name)"
            guard html.contains("href=\"/MetaCubeX/mihomo/releases\(path)\"") else { return nil }
            return ReleasesResp.Asset(name: name, downloadUrl: releases + path,
                                      contentType: "application/gzip", state: "uploaded",
                                      size: nil, digest: String(match.2))
        }
    }

    private static func apiRelease(stable: Bool) async throws -> ReleasesResp {
        let route = stable ? "latest" : "tags/Prerelease-Alpha"
        let url = "https://api.github.com/repos/MetaCubeX/mihomo/releases/\(route)"
		let urlRequest = URLRequest(url: .init(string: url)!,
		                            cachePolicy: .reloadIgnoringCacheData)
		do {
			let (data, _) = try await URLSession.shared.data(for: urlRequest)
			if let msg = try? JSON(data: data)["message"].string {
				if msg.starts(with: "API rate limit") {
					throw AlphaMetaError.apiRateLimit
				}
			}
			return try JSONDecoder().decode(ReleasesResp.self, from: data)
		} catch {
			if case AlphaMetaError.apiRateLimit = error {
				throw error
			}
			throw AlphaMetaError.fetchReleaseInfoFailed
		}
	}
    
    static func selectCoreAsset(_ assets: [ReleasesResp.Asset], architecture: String,
                                stableTag: String? = nil) -> ReleasesResp.Asset? {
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
            let base = "mihomo-darwin-\(build)-"
            if let stableTag {
                if let asset = assets.first(where: { $0.state == "uploaded" && $0.name == base + stableTag + ".gz" }) {
                    return asset
                }
                continue
            }
            let prefix = base + "alpha-"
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
        if let digest = asset.digest, digest.hasPrefix("sha256:"), digest.count == 71 {
            return String(digest.dropFirst(7)).lowercased()
        }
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

    private final class DownloadObserver: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let updates = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            updates.continuation.yield(Int(totalBytesWritten))
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {}
    }

    static func downloadCore(_ asset: ReleasesResp.Asset,
                             progress: @MainActor (Int, Int?) -> Void) async throws -> Data {
		do {
            let resp = try await HTTPClient.shared.execute(.init(url: asset.downloadUrl), timeout: .minutes(1))
            guard resp.status.code == 200 else { throw URLError(.badServerResponse) }
            let length = resp.headers.first(name: "Content-Length").flatMap(Int.init) ?? asset.size
            let total = length.flatMap { $0 > 0 ? $0 : nil }
            var data = Data()
            var lastUpdate = ContinuousClock.now
            await progress(0, total)
            for try await chunk in resp.body {
                data.append(contentsOf: chunk.readableBytesView)
                if lastUpdate.duration(to: .now) >= .milliseconds(100) {
                    await progress(data.count, total)
                    lastUpdate = .now
                }
            }
            guard !data.isEmpty, total == nil || data.count == total else { throw AlphaMetaError.downloadCoreFailed }
            await progress(data.count, total)
            return data
        } catch {
            try Task.checkCancellation()
            // A core restart can invalidate pooled connections. Retry once using
            // the system proxy settings and a fresh session, including redirects.
            guard let url = URL(string: asset.downloadUrl) else { throw AlphaMetaError.downloadCoreFailed }
            let session = URLSession(configuration: .ephemeral)
            defer { session.finishTasksAndInvalidate() }
            let observer = DownloadObserver()
            let total = asset.size.flatMap { $0 > 0 ? $0 : nil }
            await progress(0, total)
            async let result = retryDownload(session, url: url, observer: observer)
            for await bytes in observer.updates.stream { await progress(bytes, total) }
            let data = try await result
            guard !data.isEmpty, total == nil || total == data.count else { throw AlphaMetaError.downloadCoreFailed }
            await progress(data.count, total)
            return data
        }
    }

    private static func retryDownload(_ session: URLSession, url: URL, observer: DownloadObserver) async throws -> Data {
        defer { observer.updates.continuation.finish() }
        let (file, response) = try await session.download(from: url, delegate: observer)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else {
            throw NSError(domain: "CoreDownload", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "Core download failed.") + " (HTTP \(http.statusCode))"
            ])
        }
        return try Data(contentsOf: file)
    }

    static func verifiedBinary(_ data: Data, checksum: String) throws -> Data {
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == checksum else {
            throw AlphaMetaError.checksumFailed
        }
        return try data.gunzipped()
    }
}
