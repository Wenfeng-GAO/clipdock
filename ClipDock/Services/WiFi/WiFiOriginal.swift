import AVFoundation
import CryptoKit
import Foundation
import Photos

/// Keep the original AVAsset alive until its chunks are staged, just as the
/// direct USB path does. Compositions need a temporary PhotoKit resource.
final class WiFiOriginal {
    let video: WiFiVideo
    let displayName: String
    private let url: URL
    private let asset: AVURLAsset?
    private let temporary: Bool
    private static let reserve: Int64 = 512 * 1024 * 1024

    private init(video: WiFiVideo, displayName: String, url: URL, asset: AVURLAsset?) {
        self.video = video
        self.displayName = displayName
        self.url = url
        self.asset = asset
        self.temporary = asset == nil
    }

    deinit {
        if temporary { VideoMigrationService.removeTemporaryFile(url) }
    }

    static func discover(since: Date?) async -> [String] {
        let videos = await VideoLibraryService().fetchVideosSortedByDate()
        return videos.compactMap { video in
            if let since, video.creationDate < since { return nil }
            return video.id
        }
    }

    static func open(id: String, allowCloud: Bool, storage: WiFiStorage) async throws -> WiFiOriginal {
        try Task.checkCancellation()
        guard let item = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject,
              item.mediaType == .video,
              let resource = PHAssetResource.assetResources(for: item).first(where: { $0.type == .video })
        else { throw WiFiFailure.missing }
        let expected = AssetResourceByteCount.fileSizeBytes(of: resource)
        let ext = (resource.originalFilename as NSString).pathExtension.lowercased()
        guard ["mov", "mp4", "m4v", "avi", "3gp", "mpg", "mpeg", "m2ts", "mts", "qt"].contains(ext)
        else { throw WiFiFailure.unsupported }

        func original(_ url: URL, _ bytes: Int64, asset: AVURLAsset?) -> WiFiOriginal {
            let date = DateFormatter()
            date.locale = Locale(identifier: "en_US_POSIX")
            date.dateFormat = "yyyyMMdd_HHmmss"
            let stamp = date.string(from: item.creationDate ?? Date(timeIntervalSince1970: 0))
            let key = SHA256.hash(data: Data("\(id)|\(resource.originalFilename)|\(bytes)".utf8)).hex
            let name = "ClipDock_\(stamp)_\(key).\(ext)"
            return WiFiOriginal(video: WiFiVideo(assetID: id, filename: name, bytes: bytes),
                                displayName: resource.originalFilename, url: url, asset: asset)
        }

        do {
            if let asset = try await VideoMigrationService.originalVideo(for: item, allowNetwork: allowCloud, progress: { _ in }),
               asset.url.isFileURL, let bytes = CopySizeVerifier().destinationFileSizeBytes(at: asset.url),
               bytes > 0, expected == nil || bytes == expected {
                return original(asset.url, bytes, asset: asset)
            }
        } catch {
            try Task.checkCancellation()
            // A failed AVAsset request can still have an exportable original resource.
        }

        let temp = storage.cache.appendingPathComponent(UUID().uuidString).appendingPathExtension("source")
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = allowCloud
        try checkSpace(for: expected ?? WiFiVideo.partBytes, in: storage.cache)
        do {
            try Data().write(to: temp, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
            let handle = try FileHandle(forWritingTo: temp)
            do {
                try await VideoMigrationService.readResource(resource, options: options) { data in
                    try handle.write(contentsOf: data)
                }
            } catch {
                try handle.close()
                throw error
            }
            try handle.close()
            try Task.checkCancellation()
            guard let bytes = CopySizeVerifier().destinationFileSizeBytes(at: temp), bytes > 0,
                  expected == nil || bytes == expected else { throw WiFiFailure.invalidReceipt }
            return original(temp, bytes, asset: nil)
        } catch {
            VideoMigrationService.removeTemporaryFile(temp)
            try Task.checkCancellation()
            if !allowCloud && (error as NSError).domain == PHPhotosErrorDomain { throw WiFiFailure.unavailable }
            throw error
        }
    }

    static func checkSpace(for bytes: Int64, in directory: URL) throws {
        if let free = FileVolumeCapacityReader().snapshot(at: directory).availableBytes,
           free - reserve < bytes * 2 {
            throw WiFiFailure.phoneFull
        }
    }

    func stage(_ index: Int, in storage: WiFiStorage) async throws -> WiFiPart {
        try Task.checkCancellation()
        guard (0..<video.partCount).contains(index) else { throw WiFiFailure.invalidReceipt }
        try Self.checkSpace(for: video.size(of: index), in: storage.cache)
        let id = UUID()
        let path = storage.partURL(id)
        do {
            try Data().write(to: path, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
            let source = try FileHandle(forReadingFrom: url)
            defer { try? source.close() }
            try source.seek(toOffset: UInt64(index) * UInt64(WiFiVideo.partBytes))
            let output = try FileHandle(forWritingTo: path)
            var hash = SHA256()
            var remaining = video.size(of: index)
            do {
                while remaining > 0 {
                    try Task.checkCancellation()
                    guard let data = try source.read(upToCount: Int(min(remaining, 1024 * 1024))),
                          !data.isEmpty else { throw WiFiFailure.unavailable }
                    hash.update(data: data)
                    try output.write(contentsOf: data)
                    remaining -= Int64(data.count)
                }
            } catch {
                try output.close()
                throw error
            }
            try output.close()
            return WiFiPart(id: id, video: video, index: index, digest: hash.finalize().hex)
        } catch {
            VideoMigrationService.removeTemporaryFile(path)
            throw error
        }
    }
}
