import Foundation
import OSLog
import Photos
import os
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
    case destinationFull(String)
    case verificationFailed(String)

    static func writeError(_ error: Error) -> Self {
        let cause = error as NSError
        let underlying = cause.userInfo[NSUnderlyingErrorKey] as? NSError
        let full = [cause, underlying].compactMap { $0 }.contains {
            ($0.domain == NSCocoaErrorDomain && $0.code == CocoaError.fileWriteOutOfSpace.rawValue)
                || ($0.domain == NSPOSIXErrorDomain && $0.code == Int(ENOSPC))
        }
        let message = VideoMigrationService.details(error)
        return full ? .destinationFull(message) : .copyFailed(message)
    }

    var isDestinationError: Bool {
        switch self {
        case .copyFailed, .destinationFull, .verificationFailed: return true
        default: return false
        }
    }

    var stage: String {
        switch self {
        case .noTargetFolder, .targetFolderNotWritable, .targetFolderPermissionExpired: return "folderAccess"
        case .assetNotFound, .noVideoResource: return "assetLookup"
        case .exportFailed: return "sourceRead"
        case .copyFailed, .destinationFull: return "driveWrite"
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
        case .destinationFull(let message):
            return L10n.tr("The destination is out of space. Choose a folder with enough space.") + " " + message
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

    /// Standalone copies have independent destination health, just like separate batches.
    func copyOriginal(
        at source: URL, to destination: URL, expectedBytes: Int64, profiler: MigrationProfiler = MigrationProfiler()
    ) async throws -> SizeVerificationResult {
        try await VideoCopyDestination(sizeVerifier: sizeVerifier).copyOriginal(
            at: source, to: destination, expectedBytes: expectedBytes, profiler: profiler
        )
    }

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
            failBatch(.writeError(error))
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

        return await runPipeline(
            assetIDs, to: targetFolderURL, attempt: attempt, profiler: profiler, progress: progress
        ) { id in
            guard let asset = assetsByID[id] else { return .unavailable(id, .assetNotFound) }
            let resources = PHAssetResource.assetResources(for: asset)
            guard let resource = resources.first(where: { $0.type == .video })
                ?? resources.first(where: { $0.type == .pairedVideo }) else {
                return .unavailable(id, .noVideoResource)
            }
            return MigrationInput(
                assetID: id, displayName: resource.originalFilename,
                outputName: Self.makeOutputFilename(asset: asset, originalFilename: resource.originalFilename),
                expectedBytes: AssetResourceByteCount.fileSizeBytes(of: resource) ?? 0
            ) { destination, drive, worker in
                try await Self.export(
                    asset: asset, resource: resource, to: destination, drive: drive, profiler: worker
                )
            }
        }
    }

    private static func export(
        asset: PHAsset, resource: PHAssetResource, to destination: URL,
        drive: VideoCopyDestination, profiler: MigrationProfiler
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
                return try await drive.copyOriginal(at: original.url, to: destination, expectedBytes: bytes, profiler: profiler)
            }
        } catch VideoMigrationError.exportFailed(let reason) {
            originalError = reason
        }

        // A composition or an unavailable URL still needs a byte-for-byte resource export.
        try await drive.checkActive()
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
                try await exportResource(resource, to: temp, options: options)
            }
        } catch {
            let reasons = [originalError, Self.details(error)].compactMap { $0 }
            throw VideoMigrationError.exportFailed(reasons.joined(separator: "\n"))
        }
        guard let bytes = CopySizeVerifier().destinationFileSizeBytes(at: temp), bytes > 0 else {
            throw VideoMigrationError.exportFailed(L10n.tr("Photos returned an empty file."))
        }
        return try await drive.copyOriginal(at: temp, to: destination, expectedBytes: expected ?? bytes, profiler: profiler)
    }

    static func originalVideo(
        for asset: PHAsset, allowNetwork: Bool = true,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> AVURLAsset? {
        let manager = PHImageManager.default()
        return try await photoRequest(cancel: { manager.cancelImageRequest($0) }) { completion in
            let options = PHVideoRequestOptions()
            options.version = .original
            options.isNetworkAccessAllowed = allowNetwork
            options.progressHandler = { fraction, _, _, _ in progress(fraction) }
            return manager.requestAVAsset(forVideo: asset, options: options) { video, _, info in
                if info?[PHImageCancelledKey] as? Bool == true {
                    completion(.failure(CancellationError()))
                } else if let error = info?[PHImageErrorKey] as? Error {
                    completion(.failure(VideoMigrationError.exportFailed(Self.details(error))))
                } else {
                    completion(.success(video as? AVURLAsset))
                }
            }
        }
    }

    /// Both PhotoKit APIs return a request ID after the callbacks are registered.
    /// Cancellation may arrive before that ID is available.
    private static func photoRequest<Value>(
        cancel: @escaping @Sendable (Int32) -> Void,
        start: (@escaping (Result<Value, Error>) -> Void) -> Int32
    ) async throws -> Value {
        let request = OSAllocatedUnfairLock(initialState: (id: Int32?.none, cancelled: false))
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let id = start { continuation.resume(with: $0) }
                let cancelled = request.withLock { state in
                    state.id = id
                    return state.cancelled
                }
                if cancelled { cancel(id) }
            }
        } onCancel: {
            let id = request.withLock { state in
                state.cancelled = true
                return state.id
            }
            if let id { cancel(id) }
        }
    }

    /// Resource callbacks run on a serial queue. Keep only one chunk in memory and
    /// wait for completion before removing a cancelled or incomplete temporary file.
    private static func exportResource(
        _ resource: PHAssetResource, to url: URL, options: PHAssetResourceRequestOptions
    ) async throws {
        try Data().write(to: url, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: url)
        do {
            try await readResource(resource, options: options) { try handle.write(contentsOf: $0) }
        } catch {
            try handle.close()
            throw error
        }
        try handle.close()
    }

    static func readResource(
        _ resource: PHAssetResource, options: PHAssetResourceRequestOptions,
        consume: @escaping (Data) throws -> Void
    ) async throws {
        let manager = PHAssetResourceManager.default()
        let _: Void = try await photoRequest(cancel: { manager.cancelDataRequest($0) }) { completion in
            var readError: Error?
            return manager.requestData(for: resource, options: options) { data in
                guard readError == nil else { return }
                do {
                    try consume(data)
                } catch {
                    readError = error
                }
            } completionHandler: { error in
                if let failure = readError ?? error {
                    completion(.failure(failure))
                } else {
                    completion(.success(()))
                }
            }
        }
    }

    static func videoDuration(at url: URL) async throws -> TimeInterval {
        let video = AVURLAsset(url: url)
        let duration = try await video.load(.duration).seconds
        let tracks = try await video.loadTracks(withMediaType: .video)
        guard duration.isFinite, duration > 0, !tracks.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return duration
    }

    static func removeTemporaryFile(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
            // The export may have failed before creating a file.
        } catch {
            let cause = error as NSError
            Logger().error("Temporary file cleanup failed: \(cause.domain, privacy: .public) (\(cause.code))")
        }
    }

    static func details(_ error: Error) -> String {
        let nsError = error as NSError
        var message = "\(nsError.domain) (\(nsError.code)) · \(nsError.localizedDescription)"
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            message += " · \(underlying.domain) (\(underlying.code))"
        }
        return message
    }

    static func makeOutputFilename(asset: PHAsset, originalFilename: String) -> String {
        let date = asset.creationDate ?? Date()
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd_HHmmss"

        let base = "ClipDock_\(fmt.string(from: date))"
        let ext = (originalFilename as NSString).pathExtension
        let safeExt = ext.isEmpty ? "mov" : ext
        return "\(base).\(safeExt)"
    }
}
