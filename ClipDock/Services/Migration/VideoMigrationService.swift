import Foundation
import OSLog
import Photos
import AVFoundation

struct MigrationProgress: Sendable {
    let completed: Int
    let total: Int
    let currentFilename: String?
    let isIndeterminate: Bool
    var files: [MigrationFileSnapshot] = []

    var fraction: Double {
        guard total > 0 else { return 0 }
        return Double(completed) / Double(total)
    }
}

enum VideoMigrationError: LocalizedError {
    case noTargetFolder
    case targetFolderNotWritable
    case targetFolderPermissionExpired
    case assetNotFound
    case noVideoResource
    case exportFailed(String)
    case copyFailed(String)
    case verificationFailed(String)

    var stage: String {
        switch self {
        case .noTargetFolder, .targetFolderNotWritable, .targetFolderPermissionExpired: return "folderAccess"
        case .assetNotFound, .noVideoResource: return "assetLookup"
        case .exportFailed: return "sourceRead"
        case .copyFailed: return "driveWrite"
        case .verificationFailed: return "videoVerification"
        }
    }

    var errorDescription: String? {
        switch self {
        case .noTargetFolder:
            return L10n.tr("No external folder selected.")
        case .targetFolderNotWritable:
            return L10n.tr("External folder is not writable.")
        case .targetFolderPermissionExpired:
            return L10n.tr("External folder permission expired. Please choose the external folder again.")
        case .assetNotFound:
            return L10n.tr("Selected video could not be found in the photo library.")
        case .noVideoResource:
            return L10n.tr("No exportable video resource found for this item.")
        case .exportFailed(let message):
            return L10n.tr("Export failed: %@", message)
        case .copyFailed(let message):
            return L10n.tr("Drive write failed: %@", message)
        case .verificationFailed(let message):
            return L10n.tr("Copy verification failed: %@", message)
        }
    }
}

protocol VideoMigrating {
    func migrateVideoAssetIDs(
        _ assetIDs: [String],
        to targetFolderURL: URL,
        retryNumber: Int,
        progress: @escaping @Sendable (MigrationProgress) -> Void,
        onResult: @escaping @Sendable (MigrationRunResult) -> Void
    ) async
}

/// Exports original video resources to a chosen external folder, then size-checks each copy.
struct VideoMigrationService: VideoMigrating {
    var sizeVerifier: any CopySizeVerifying = CopySizeVerifier()
    var historyStore: MigrationHistoryStoring = MigrationHistoryStore()

    func migrateVideoAssetIDs(
        _ assetIDs: [String],
        to targetFolderURL: URL,
        retryNumber: Int = 0,
        progress: @escaping @Sendable (MigrationProgress) -> Void,
        onResult: @escaping @Sendable (MigrationRunResult) -> Void
    ) async {
        guard !assetIDs.isEmpty else { return }

        let profiler = MigrationProfiler(retryNumber: retryNumber)
        let attempt = MigrationHistoryRecord.begin(target: targetFolderURL, requestedCount: assetIDs.count)
        func finish(_ result: MigrationRunResult) {
            var completed = result
            let status: MigrationPerformance.Status = result.totalCount < assetIDs.count ? .stopped : .finished
            let record = attempt.recording(result, performance: profiler.snapshot(status))
            completed.report = record
            do {
                try historyStore.append(record)
            } catch {
                completed.historySaveError = Self.details(error)
                Logger().error("Could not save migration history: \(error.localizedDescription)")
            }
            onResult(completed)
        }

        func failBatch(_ error: VideoMigrationError) {
            let message = error.localizedDescription
            let failures = assetIDs.map { MigrationItemFailure(assetID: $0, message: message, stage: error.stage) }
            finish(MigrationRunResult(successes: [], failures: failures, destinationIssue: message))
        }

        profiler.enter(.coordination)
        guard targetFolderURL.startAccessingSecurityScopedResource() else {
            failBatch(.targetFolderPermissionExpired)
            return
        }
        defer { targetFolderURL.stopAccessingSecurityScopedResource() }
        do {
            try ExternalStorageService.probeWritableFolder(targetFolderURL)
        } catch {
            failBatch(.copyFailed(Self.details(error)))
            return
        }

        let result = await copyVideos(assetIDs, to: targetFolderURL, attempt: attempt, profiler: profiler, progress: progress)
        finish(result)
    }

    /// The caller holds access to the destination for the entire batch.
    private func copyVideos(
        _ assetIDs: [String],
        to targetFolderURL: URL,
        attempt: MigrationHistoryRecord,
        profiler: MigrationProfiler,
        progress: @Sendable (MigrationProgress) -> Void
    ) async -> MigrationRunResult {
        profiler.enter(.prepare)
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: nil)
        var assetsByID: [String: PHAsset] = [:]
        assets.enumerateObjects { asset, _, _ in assetsByID[asset.localIdentifier] = asset }

        var result = MigrationRunResult(successes: [], failures: [])
        var health = DestinationHealth()
        for (index, assetID) in assetIDs.enumerated() {
            if Task.isCancelled { break }
            profiler.beginItem()
            var file = MigrationFileSnapshot(
                assetID: assetID, displayName: assetID, expectedBytes: 0,
                actualBytes: nil, destinationURL: nil, status: .copying
            )
            var copyError: VideoMigrationError?
            do {
                guard let asset = assetsByID[assetID] else { throw VideoMigrationError.assetNotFound }
                let resources = PHAssetResource.assetResources(for: asset)
                guard let resource = resources.first(where: { $0.type == .video })
                    ?? resources.first(where: { $0.type == .pairedVideo }) else {
                    throw VideoMigrationError.noVideoResource
                }
                file.displayName = resource.originalFilename
                file.expectedBytes = AssetResourceByteCount.fileSizeBytes(of: resource) ?? 0
                progress(MigrationProgress(
                    completed: index, total: assetIDs.count, currentFilename: file.displayName,
                    isIndeterminate: true, files: [file]
                ))

                let outputName = makeOutputFilename(asset: asset, originalFilename: resource.originalFilename)
                profiler.enter(.coordination)
                let destination = uniqueDestinationURL(folderURL: targetFolderURL, filename: outputName)
                let verification = try await export(asset: asset, resource: resource, to: destination, profiler: profiler)
                file.status = CopySizeVerifier.status(for: verification)
                switch verification {
                case .match(let bytes):
                    file.destinationURL = destination
                    file.actualBytes = bytes
                    file.expectedBytes = bytes
                    result.successes.append(.init(
                        assetID: assetID, destinationURL: destination, bytes: bytes, sourceBytes: bytes
                    ))
                case .mismatch(let expected, let actual):
                    file.expectedBytes = expected
                    file.actualBytes = actual
                    result.sizeMismatches.append(.init(
                        assetID: assetID, destinationURL: destination, expectedBytes: expected,
                        actualBytes: actual, fileWasMissing: false, displayName: file.displayName
                    ))
                case .missingFile(let expected):
                    file.expectedBytes = expected
                    result.sizeMismatches.append(.init(
                        assetID: assetID, destinationURL: destination, expectedBytes: expected,
                        actualBytes: 0, fileWasMissing: true, displayName: file.displayName
                    ))
                }
            } catch {
                if Task.isCancelled { break }
                copyError = error as? VideoMigrationError
                let message = error.localizedDescription
                result.failures.append(.init(
                    assetID: assetID, message: message, displayName: file.displayName,
                    stage: copyError?.stage ?? "sourceRead"
                ))
                file.status = .failed(message)
            }

            profiler.recordOutcome(file)
            profiler.enter(.coordination)
            result.destinationIssue = health.check(after: copyError, mismatch: file.status.isMismatch, at: targetFolderURL)
            profiler.enter(.other)
            if result.destinationIssue != nil {
                result.pendingAssetIDs = Array(assetIDs.dropFirst(index + 1))
            } else if index + 1 < assetIDs.count, !file.status.isVerified || profiler.checkpointDue {
                do {
                    try historyStore.append(attempt.recording(result, performance: profiler.snapshot(.checkpoint)))
                } catch {
                    // finish() retries with the complete snapshot and surfaces any persistent failure.
                    Logger().error("Could not save migration checkpoint: \(error.localizedDescription)")
                }
            }

            // The view model retains prior rows. Replaying the entire batch here stalls large selections.
            progress(MigrationProgress(
                completed: index + 1, total: assetIDs.count, currentFilename: file.displayName,
                isIndeterminate: false, files: [file]
            ))
            if result.destinationIssue != nil { break }
        }
        return result
    }

    private func export(
        asset: PHAsset, resource: PHAssetResource, to destination: URL, profiler: MigrationProfiler
    ) async throws -> SizeVerificationResult {
        profiler.enter(.prepare)
        let expected = AssetResourceByteCount.fileSizeBytes(of: resource)
        // An unmodified file URL avoids a second full-size copy on the phone. Keep its
        // AVAsset alive until copying is complete, including for originals fetched from iCloud.
        var originalError: String?
        do {
            let original = try await profiler.photoRequest(.prepare) { progress in
                try await originalVideo(for: asset, progress: progress)
            }
            defer { withExtendedLifetime(original) {} }
            profiler.enter(.prepare)
            if let original, original.url.isFileURL,
               let bytes = CopySizeVerifier().destinationFileSizeBytes(at: original.url),
               bytes > 0, expected == nil || expected == bytes {
                profiler.recordPath(temporary: false)
                return try await copyOriginal(at: original.url, to: destination, expectedBytes: bytes, profiler: profiler)
            }
        } catch VideoMigrationError.exportFailed(let reason) {
            originalError = reason
        }

        // A composition or an unavailable URL still needs a byte-for-byte resource export.
        try Task.checkCancellation()
        profiler.recordPath(temporary: true)
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("clipdock_export_\(UUID().uuidString)")
            .appendingPathExtension(destination.pathExtension)
        defer { Self.removeTemporaryFile(temp) }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        do {
            try await profiler.photoRequest(.temporaryExport) { progress in
                options.progressHandler = progress
                try await PHAssetResourceManager.default().writeData(for: resource, toFile: temp, options: options)
            }
        } catch {
            let reasons = [originalError, Self.details(error)].compactMap { $0 }
            throw VideoMigrationError.exportFailed(reasons.joined(separator: "\n"))
        }
        guard let bytes = CopySizeVerifier().destinationFileSizeBytes(at: temp), bytes > 0 else {
            throw VideoMigrationError.exportFailed(L10n.tr("Photos returned an empty file."))
        }
        return try await copyOriginal(at: temp, to: destination, expectedBytes: expected ?? bytes, profiler: profiler)
    }

    private func originalVideo(for asset: PHAsset, progress: @escaping @Sendable (Double) -> Void) async throws -> AVURLAsset? {
        try await withCheckedThrowingContinuation { continuation in
            let options = PHVideoRequestOptions()
            options.version = .original
            options.isNetworkAccessAllowed = true
            options.progressHandler = { fraction, _, _, _ in progress(fraction) }
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { video, _, info in
                if info?[PHImageCancelledKey] as? Bool == true {
                    continuation.resume(throwing: CancellationError())
                } else if let error = info?[PHImageErrorKey] as? Error {
                    continuation.resume(throwing: VideoMigrationError.exportFailed(Self.details(error)))
                } else {
                    continuation.resume(returning: video as? AVURLAsset)
                }
            }
        }
    }

    func copyOriginal(
        at source: URL, to destination: URL, expectedBytes: Int64, profiler: MigrationProfiler = MigrationProfiler()
    ) async throws -> SizeVerificationResult {
        try Task.checkCancellation()
        profiler.enter(.prepare)
        defer { profiler.enter(.other) }
        // Photos may report the duration of an edit (e.g. a trim or slow motion).
        // Compare the two files that actually participate in the copy.
        let sourceDuration: TimeInterval
        do {
            sourceDuration = try await Self.videoDuration(at: source)
        } catch {
            throw VideoMigrationError.exportFailed(Self.details(error))
        }
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent("ClipDock_partial_\(UUID().uuidString)")
            .appendingPathExtension(destination.pathExtension)
        var published = false
        defer {
            if !published { Self.removeTemporaryFile(staging) }
        }
        do {
            try Task.checkCancellation()
            profiler.enter(.coordination)
            try coordinatedCopy(from: source, to: staging, profiler: profiler)
        } catch let error as CocoaError where error.code == .fileReadNoPermission || error.code == .fileReadNoSuchFile {
            throw VideoMigrationError.exportFailed(Self.details(error))
        } catch {
            // copyItem can name the source for Cocoa error 4 even when the target folder vanished.
            if (error as NSError).domain == NSCocoaErrorDomain,
               (error as NSError).code == CocoaError.fileNoSuchFile.rawValue,
               !FileManager.default.fileExists(atPath: source.path) {
                throw VideoMigrationError.exportFailed(Self.details(error))
            }
            throw VideoMigrationError.copyFailed(Self.details(error))
        }
        profiler.enter(.verification)
        let verification = sizeVerifier.verify(expectedBytes: expectedBytes, at: staging)
        switch verification {
        case .match(let bytes), .mismatch(_, let bytes):
            profiler.recordWrite(bytes: bytes)
        case .missingFile:
            break
        }
        guard case .match = verification else { return verification }

        let duration: TimeInterval
        do {
            duration = try await Self.videoDuration(at: staging)
        } catch {
            throw VideoMigrationError.verificationFailed(Self.details(error))
        }
        guard abs(duration - sourceDuration) <= max(2.0, sourceDuration * 0.10) else {
            throw VideoMigrationError.verificationFailed(
                L10n.tr("Duration differs (original %.1f s, copy %.1f s).", sourceDuration, duration)
            )
        }
        try Task.checkCancellation()
        do {
            profiler.enter(.coordination)
            try publish(staging, to: destination)
            published = true
        } catch {
            throw VideoMigrationError.copyFailed(Self.details(error))
        }
        profiler.enter(.verification)
        return sizeVerifier.verify(expectedBytes: expectedBytes, at: destination)
    }

    private static func videoDuration(at url: URL) async throws -> TimeInterval {
        let video = AVURLAsset(url: url)
        let duration = try await video.load(.duration).seconds
        let tracks = try await video.loadTracks(withMediaType: .video)
        guard duration.isFinite, duration > 0, !tracks.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return duration
    }

    private static func removeTemporaryFile(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
            // The export may have failed before creating a file.
        } catch {
            let cause = error as NSError
            Logger().error("Temporary file cleanup failed: \(cause.domain, privacy: .public) (\(cause.code))")
        }
    }

    fileprivate static func details(_ error: Error) -> String {
        let nsError = error as NSError
        var message = "\(nsError.domain) (\(nsError.code)) · \(nsError.localizedDescription)"
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            message += " · \(underlying.domain) (\(underlying.code))"
        }
        return message
    }

    private func makeOutputFilename(asset: PHAsset, originalFilename: String) -> String {
        let date = asset.creationDate ?? Date()
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd_HHmmss"

        let base = "ClipDock_\(fmt.string(from: date))"
        let ext = (originalFilename as NSString).pathExtension
        let safeExt = ext.isEmpty ? "mov" : ext
        return "\(base).\(safeExt)"
    }

    private func uniqueDestinationURL(folderURL: URL, filename: String) -> URL {
        let fm = FileManager.default
        var candidate = folderURL.appendingPathComponent(filename)
        if !fm.fileExists(atPath: candidate.path) {
            return candidate
        }

        let stem = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        for i in 2...9999 {
            let newName = ext.isEmpty ? "\(stem)_\(i)" : "\(stem)_\(i).\(ext)"
            candidate = folderURL.appendingPathComponent(newName)
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }

        // Fallback: add UUID.
        let uuidName = ext.isEmpty ? "\(stem)_\(UUID().uuidString)" : "\(stem)_\(UUID().uuidString).\(ext)"
        return folderURL.appendingPathComponent(uuidName)
    }

    private func coordinatedCopy(from sourceURL: URL, to destinationURL: URL, profiler: MigrationProfiler) throws {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var innerError: Error?

        coordinator.coordinate(
            readingItemAt: sourceURL,
            options: [],
            writingItemAt: destinationURL,
            options: [],
            error: &coordinationError
        ) { coordinatedSourceURL, coordinatedDestinationURL in
            profiler.enter(.write)
            defer { profiler.enter(.coordination) }
            do {
                try FileManager.default.copyItem(at: coordinatedSourceURL, to: coordinatedDestinationURL)
            } catch {
                innerError = error
            }
        }

        if let coordinationError {
            throw coordinationError
        }
        if let innerError { throw innerError }
    }

    private func publish(_ staging: URL, to destination: URL) throws {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var moveError: Error?
        coordinator.coordinate(
            writingItemAt: staging, options: .forMoving,
            writingItemAt: destination, options: [], error: &coordinationError
        ) { source, target in
            do {
                // moveItem fails on collision, including a name taken during a long download.
                try FileManager.default.moveItem(at: source, to: target)
            } catch {
                moveError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let moveError { throw moveError }
    }
}

/// A failed verification can be the first sign that the drive has disappeared.
struct DestinationHealth {
    private var consecutiveWriteErrors = 0

    mutating func check(after error: VideoMigrationError?, mismatch: Bool, at folder: URL) -> String? {
        switch error {
        case .copyFailed:
            consecutiveWriteErrors += 1
        case .verificationFailed:
            consecutiveWriteErrors = 0
        default:
            consecutiveWriteErrors = 0
            guard mismatch else { return nil }
        }
        do {
            try ExternalStorageService.probeWritableFolder(folder)
        } catch {
            return L10n.tr("Destination check failed. %@", VideoMigrationService.details(error))
        }
        // A small probe can still succeed when the provider rejects large copies.
        if consecutiveWriteErrors >= 3 {
            return L10n.tr("Three consecutive writes failed. Check the drive and folder.")
        }
        return nil
    }
}
