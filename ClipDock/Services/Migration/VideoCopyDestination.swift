import Foundation

/// Each attempt owns its writer. The synchronous file operations are serialized.
/// Loading video tracks suspends this actor, so another file can be written meanwhile.
actor VideoCopyDestination {
    private let sizeVerifier: any CopySizeVerifying
    private let readCopyDuration: @Sendable (URL) async throws -> TimeInterval
    private var health = DestinationHealth()
    private(set) var issue: String?

    init(
        sizeVerifier: any CopySizeVerifying = CopySizeVerifier(),
        readCopyDuration: @escaping @Sendable (URL) async throws -> TimeInterval = {
            try await VideoMigrationService.videoDuration(at: $0)
        }
    ) {
        self.sizeVerifier = sizeVerifier
        self.readCopyDuration = readCopyDuration
    }

    nonisolated func copyOriginal(
        at source: URL, to destination: URL, expectedBytes: Int64, profiler: MigrationProfiler = MigrationProfiler()
    ) async throws -> SizeVerificationResult {
        try Task.checkCancellation()
        profiler.enter(.prepare)
        defer { profiler.enter(.other) }
        // Photos may report the duration of an edit (e.g. a trim or slow motion).
        // Compare the two files that actually participate in the copy.
        let sourceDuration: TimeInterval
        do {
            sourceDuration = try await VideoMigrationService.videoDuration(at: source)
        } catch {
            throw VideoMigrationError.exportFailed(VideoMigrationService.details(error))
        }
        profiler.enter(nil)
        return try await copy(
            from: source, to: destination, expectedBytes: expectedBytes,
            sourceDuration: sourceDuration, profiler: profiler
        )
    }

    private func copy(
        from source: URL, to destination: URL, expectedBytes: Int64,
        sourceDuration: TimeInterval, profiler: MigrationProfiler
    ) async throws -> SizeVerificationResult {
        try checkActive()
        let folder = destination.deletingLastPathComponent()
        do {
            let result = try await stageAndVerify(
                from: source, to: destination, expectedBytes: expectedBytes,
                sourceDuration: sourceDuration, profiler: profiler
            )
            if case .match = result {
                health.didWrite()
            } else {
                issue = health.check(after: nil, mismatch: true, at: folder)
            }
            return result
        } catch let error as VideoMigrationError {
            if issue == nil {
                issue = health.check(after: error, mismatch: false, at: folder)
            }
            throw error
        }
    }

    func checkActive() throws {
        try Task.checkCancellation()
        if issue != nil { throw CancellationError() }
    }

    private func stageAndVerify(
        from source: URL, to destination: URL, expectedBytes: Int64,
        sourceDuration: TimeInterval, profiler: MigrationProfiler
    ) async throws -> SizeVerificationResult {
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent("ClipDock_partial_\(UUID().uuidString)")
            .appendingPathExtension(destination.pathExtension)
        var published = false
        defer {
            if !published { VideoMigrationService.removeTemporaryFile(staging) }
        }
        do {
            profiler.enter(.coordination)
            try coordinatedCopy(from: source, to: staging, profiler: profiler)
        } catch let error as CocoaError where error.code == .fileReadNoPermission || error.code == .fileReadNoSuchFile {
            throw VideoMigrationError.exportFailed(VideoMigrationService.details(error))
        } catch {
            // copyItem can name the source for Cocoa error 4 even when the target folder vanished.
            if (error as NSError).domain == NSCocoaErrorDomain,
               (error as NSError).code == CocoaError.fileNoSuchFile.rawValue,
               !FileManager.default.fileExists(atPath: source.path) {
                throw VideoMigrationError.exportFailed(VideoMigrationService.details(error))
            }
            throw VideoMigrationError.writeError(error)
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
            duration = try await readCopyDuration(staging)
        } catch {
            try checkActive()
            throw VideoMigrationError.verificationFailed(VideoMigrationService.details(error))
        }
        try checkActive()
        guard abs(duration - sourceDuration) <= max(2.0, sourceDuration * 0.10) else {
            throw VideoMigrationError.verificationFailed(
                L10n.tr("Duration differs (original %.1f s, copy %.1f s).", sourceDuration, duration)
            )
        }
        do {
            profiler.enter(.coordination)
            try publish(staging, to: destination)
            published = true
        } catch {
            throw VideoMigrationError.writeError(error)
        }
        profiler.enter(.verification)
        return sizeVerifier.verify(expectedBytes: expectedBytes, at: destination)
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

    mutating func didWrite() {
        consecutiveWriteErrors = 0
    }

    mutating func check(after error: VideoMigrationError?, mismatch: Bool, at folder: URL) -> String? {
        switch error {
        case .destinationFull:
            return L10n.tr("The destination is out of space. Choose a folder with enough space.")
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
