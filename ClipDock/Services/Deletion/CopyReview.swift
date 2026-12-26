import Foundation
import Photos

/// A history entry can identify candidates, never authorize removal. Reopen the
/// actual folder and compare each local Photos resource with a distinct copy.
struct CopyReview: Identifiable, Sendable {
    let record: MigrationHistoryRecord
    let assetIDs: [String]
    var id: UUID { record.id }

    init?(record: MigrationHistoryRecord, history: [MigrationHistoryRecord]) {
        let unfinished = record.unfinishedAssetIDs
        guard record.successes > 0, record.performance?.status == .stopped,
              let requested = record.requestedCount,
              unfinished.count + record.successes == requested,
              let bytes = record.performance?.verifiedBytes, bytes > 0 else { return nil }
        let selected: [String]
        if let verified = record.verifiedAssetIDs {
            selected = verified
        } else {
            // Serial releases saved just failures and the untouched tail. Only
            // consider a contiguous retry from a prior, fully recorded list.
            guard let pending = record.pendingAssetIDs, let last = pending.last else { return nil }
            let failed = record.items.filter { $0.status == .failure }.map(\.assetID)
            let lists = history.compactMap { earlier -> [String]? in
                guard earlier.finishedAt < record.startedAt,
                      earlier.targetFolderPath == record.targetFolderPath,
                      earlier.items.count >= requested else { return nil }
                let ids = earlier.items.filter { $0.status == .failure }.map(\.assetID)
                guard let end = ids.lastIndex(of: last), end + 1 >= requested else { return nil }
                let slice = ids[...end].suffix(requested)
                guard slice.suffix(pending.count).elementsEqual(pending),
                      slice.filter(unfinished.contains) == failed + pending else { return nil }
                return slice.filter { !unfinished.contains($0) }
            }
            guard let only = lists.first, lists.allSatisfy({ $0 == only }) else { return nil }
            selected = only
        }
        guard selected.count == record.successes, Set(selected).count == selected.count,
              unfinished.isDisjoint(with: selected) else { return nil }
        self.record = record
        self.assetIDs = selected
    }

    struct Match: Sendable {
        let assetID: String
        let filename: String
        let url: URL
        let bytes: Int64
        let modified: Date?
        let copyModified: Date?
    }

    enum ReviewError: LocalizedError {
        case mismatch, unavailable

        var errorDescription: String? {
            switch self {
            case .mismatch:
                return L10n.tr("Could not match all copies. Check the original folder and the videos in Photos.")
            case .unavailable:
                return L10n.tr("Connect the drive and select the original folder.")
            }
        }
    }

    func verify(folder: URL, progress: @Sendable (Int) async -> Void) async throws -> [Match] {
        guard folder.lastPathComponent == record.targetFolderPath,
              folder.startAccessingSecurityScopedResource() else { throw ReviewError.unavailable }
        defer { folder.stopAccessingSecurityScopedResource() }
        return try await verifyAccessibleFolder(folder, progress: progress)
    }

    func verifyAccessibleFolder(_ folder: URL, progress: @Sendable (Int) async -> Void) async throws -> [Match] {
        let files = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )
        let originals = try assetsByID()
        var candidates: [(id: String, resource: PHAssetResource, bytes: Int64, files: [URL])] = []
        for id in assetIDs {
            try Task.checkCancellation()
            guard let asset = originals[id], asset.creationDate != nil,
                  let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .video }),
                  let size = AssetResourceByteCount.fileSizeBytes(of: resource) else { throw ReviewError.mismatch }
            let name = VideoMigrationService.makeOutputFilename(asset: asset, originalFilename: resource.originalFilename)
            let options = try Self.copies(named: name, in: files).filter { try Self.matchesSize($0, size) }
            guard !options.isEmpty else { throw ReviewError.mismatch }
            candidates.append((id, resource, size, options))
        }
        guard candidates.reduce(Int64(0), { $0 + $1.bytes }) == record.performance?.verifiedBytes else {
            throw ReviewError.mismatch
        }

        var used = Set<URL>()
        var matches: [Match] = []
        for (id, resource, size, options) in candidates {
            // Same-second videos can have identical sizes but different content.
            var matched: URL?
            for file in options where !used.contains(file) {
                try Task.checkCancellation()
                do {
                    try await Self.compareResource(resource, with: file, bytes: size)
                    matched = file
                    break
                } catch ReviewError.mismatch {
                    continue
                }
            }
            guard let file = matched else { throw ReviewError.mismatch }
            used.insert(file)
            let attributes = try file.resourceValues(forKeys: [.contentModificationDateKey])
            matches.append(Match(
                assetID: id, filename: resource.originalFilename, url: file, bytes: size,
                modified: originals[id]?.modificationDate, copyModified: attributes.contentModificationDate
            ))
            await progress(matches.count)
        }
        return matches
    }

    private static func compareResource(_ resource: PHAssetResource, with file: URL, bytes: Int64) async throws {
        let handle = try FileHandle(forReadingFrom: file)
        do {
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = false
            try await VideoMigrationService.readResource(resource, options: options) { chunk in
                try compare(chunk, with: handle)
            }
            guard try handle.offset() == UInt64(bytes),
                  try handle.read(upToCount: 1)?.isEmpty != false else { throw ReviewError.mismatch }
        } catch {
            try handle.close()
            throw error
        }
        try handle.close()
    }

    static func compare(_ source: Data, with file: FileHandle) throws {
        var offset = source.startIndex
        while offset < source.endIndex {
            guard let chunk = try file.read(upToCount: min(source.endIndex - offset, 1_048_576)),
                  !chunk.isEmpty, chunk == source[offset..<(offset + chunk.count)] else {
                throw ReviewError.mismatch
            }
            offset += chunk.count
        }
    }

    static func copies(named name: String, in files: [URL]) -> [URL] {
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        return files.filter { file in
            let base = file.deletingPathExtension().lastPathComponent
            return file.pathExtension.lowercased() == ext.lowercased() &&
                (base == stem || base.hasPrefix(stem + "_"))
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func matchesSize(_ file: URL, _ size: Int64) throws -> Bool {
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        return values.isRegularFile == true && values.isSymbolicLink == false && values.fileSize == Int(exactly: size)
    }

    private func assetsByID() throws -> [String: PHAsset] {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else {
            throw PhotoDeletionError.deleteFailed(L10n.tr("Full Photos access is required to delete videos."))
        }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: nil)
        guard assets.count == assetIDs.count else { throw ReviewError.mismatch }
        var found: [String: PHAsset] = [:]
        for index in 0..<assets.count {
            let asset = assets.object(at: index)
            guard asset.mediaType == .video, (asset.modificationDate ?? .distantPast) <= record.finishedAt else {
                throw ReviewError.mismatch
            }
            found[asset.localIdentifier] = asset
        }
        return found
    }

    func deleteReviewedOriginals(_ matches: [Match], folder: URL) async throws {
        guard matches.map(\.assetID) == assetIDs, Set(matches.map(\.url)).count == assetIDs.count,
              folder.lastPathComponent == record.targetFolderPath,
              folder.startAccessingSecurityScopedResource() else {
            throw ReviewError.unavailable
        }
        defer { folder.stopAccessingSecurityScopedResource() }
        let current = try assetsByID()
        for match in matches {
            let url = folder.appendingPathComponent(match.url.lastPathComponent)
            guard url.standardizedFileURL.path == match.url.standardizedFileURL.path,
                  let asset = current[match.assetID], asset.modificationDate == match.modified,
                  try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == match.copyModified,
                  try Self.matchesSize(url, match.bytes) else { throw ReviewError.mismatch }
        }
        try Task.checkCancellation()
        try await PhotoDeletionService().deleteAssets(withLocalIDs: assetIDs)
    }
}
