import Foundation
import OSLog

struct MigrationInput: Sendable {
    let assetID: String
    let displayName: String
    let outputName: String
    let expectedBytes: Int64
    let copy: @Sendable (URL, VideoCopyDestination, MigrationProfiler) async throws -> SizeVerificationResult

    static func unavailable(_ id: String, _ error: VideoMigrationError) -> Self {
        Self(assetID: id, displayName: id, outputName: "unavailable.mov", expectedBytes: 0) { _, _, _ in
            throw error
        }
    }

    var snapshot: MigrationFileSnapshot {
        MigrationFileSnapshot(
            assetID: assetID, displayName: displayName, expectedBytes: expectedBytes,
            actualBytes: nil, destinationURL: nil, status: .copying
        )
    }

    fileprivate func run(to destination: URL, drive: VideoCopyDestination) async -> CopyOutcome {
        var file = snapshot
        let worker = MigrationProfiler()
        worker.beginItem()
        var failure: VideoMigrationError?
        do {
            try Task.checkCancellation()
            let verification = try await copy(destination, drive, worker)
            file.status = CopySizeVerifier.status(for: verification)
            file.destinationURL = destination
            switch verification {
            case .match(let bytes):
                file.expectedBytes = bytes
                file.actualBytes = bytes
            case .mismatch(let expected, let actual):
                file.expectedBytes = expected
                file.actualBytes = actual
            case .missingFile(let expected):
                file.expectedBytes = expected
            }
        } catch {
            failure = error as? VideoMigrationError
            // Another worker may notice the stop and cancel this task before the
            // original disk error reaches the group. Keep the triggering error.
            let stopped = await drive.issue != nil
            if failure?.isDestinationError != true && (Task.isCancelled || (stopped && error is CancellationError)) {
                file.status = .pending
            } else {
                file.status = .failed(error.localizedDescription)
            }
        }
        if file.status.isFinished { worker.recordOutcome(file) }
        return CopyOutcome(
            file: file, destination: destination, failure: failure,
            metrics: worker.snapshot(.finished)
        )
    }
}

private struct CopyOutcome: Sendable {
    let file: MigrationFileSnapshot
    let destination: URL
    let failure: VideoMigrationError?
    let metrics: MigrationPerformance

    func append(to result: inout MigrationRunResult) {
        switch file.status {
        case .verified:
            result.successes.append(.init(
                assetID: file.assetID, destinationURL: destination,
                bytes: file.expectedBytes, sourceBytes: file.expectedBytes
            ))
        case .mismatch(let expected, let actual):
            result.sizeMismatches.append(.init(
                assetID: file.assetID, destinationURL: destination, expectedBytes: expected,
                actualBytes: actual, fileWasMissing: file.actualBytes == nil, displayName: file.displayName
            ))
        case .failed(let message):
            result.failures.append(.init(
                assetID: file.assetID, message: message, displayName: file.displayName,
                stage: failure?.stage ?? "sourceRead"
            ))
        case .pending, .copying:
            break
        }
    }
}

/// One current video and up to two ahead. Leave room for Photos to cache the
/// originals as well as our fallback exports. A single large item can always run.
struct MigrationWindow {
    private var reservations: [URL: Int64] = [:]
    var count: Int { reservations.count }
    var destinations: Set<URL> { Set(reservations.keys) }

    func accepts(bytes: Int64, available: Int64?) -> Bool {
        if reservations.isEmpty { return true }
        guard count < 3, bytes > 0, let available, available > 1_000_000_000,
              !reservations.values.contains(0) else { return false }
        let budget = min((available - 1_000_000_000) / 2, 2_000_000_000)
        guard bytes <= budget, reservations.values.allSatisfy({ $0 <= budget }) else { return false }
        return reservations.values.reduce(bytes, +) <= budget
    }

    mutating func reserve(_ url: URL, bytes: Int64) {
        reservations[url] = bytes
    }

    mutating func release(_ url: URL) {
        reservations.removeValue(forKey: url)
    }
}

extension VideoMigrationService {
    /// Only this loop owns reservations, UI progress, history and the batch result.
    /// Workers may finish out of order. Drain them before releasing folder access.
    func runPipeline(
        _ assetIDs: [String], to folder: URL, attempt: MigrationHistoryRecord,
        profiler: MigrationProfiler, progress: @Sendable (MigrationProgress) -> Void,
        capacityReader: any VolumeCapacityReading = FileVolumeCapacityReader(),
        input: (String) -> MigrationInput
    ) async -> MigrationRunResult {
        let drive = VideoCopyDestination(sizeVerifier: sizeVerifier)
        var result = MigrationRunResult(successes: [], failures: [])
        var remaining = Set(assetIDs)
        var window = MigrationWindow()
        var queue = assetIDs.makeIterator()
        var next = queue.next().map(input)
        var recovering = false
        await withTaskGroup(of: CopyOutcome.self) { group in
            while true {
                let capacity = capacityReader.snapshot(at: FileManager.default.temporaryDirectory)
                while let item = next, !Task.isCancelled, result.destinationIssue == nil,
                      !recovering || window.count == 0,
                      window.accepts(bytes: item.expectedBytes, available: capacity.availableBytes) {
                    profiler.enter(.coordination)
                    let destination = uniqueDestinationURL(
                        folderURL: folder, filename: item.outputName, reserved: window.destinations
                    )
                    window.reserve(destination, bytes: item.expectedBytes)
                    progress(MigrationProgress(
                        completed: result.totalCount, total: assetIDs.count, currentFilename: item.displayName,
                        isIndeterminate: true, files: [item.snapshot]
                    ))
                    group.addTask { await item.run(to: destination, drive: drive) }
                    next = queue.next().map(input)
                }

                profiler.enter(nil)
                guard let outcome = await group.next() else { break }
                result.destinationIssue = await drive.issue
                if result.destinationIssue != nil || Task.isCancelled { group.cancelAll() }
                profiler.enter(.other)
                profiler.include(outcome.metrics)
                window.release(outcome.destination)
                let file = outcome.file
                guard file.status.isFinished else { continue }
                outcome.append(to: &result)
                remaining.remove(file.assetID)
                if !file.status.isVerified {
                    recovering = true
                } else if window.count == 0 {
                    recovering = false
                }
                if !remaining.isEmpty, !file.status.isVerified || profiler.checkpointDue {
                    var checkpoint = result
                    checkpoint.pendingAssetIDs = assetIDs.filter(remaining.contains)
                    do {
                        try historyStore.append(attempt.recording(checkpoint, performance: profiler.snapshot(.checkpoint)))
                    } catch {
                        // finish() retries the full report and surfaces persistent failures.
                        Logger().error("Could not save migration checkpoint: \(error.localizedDescription)")
                    }
                }
                progress(MigrationProgress(
                    completed: result.totalCount, total: assetIDs.count, currentFilename: file.displayName,
                    isIndeterminate: false, files: [file]
                ))
            }
        }
        result.pendingAssetIDs = assetIDs.filter(remaining.contains)
        return result
    }

    private func uniqueDestinationURL(folderURL: URL, filename: String, reserved: Set<URL>) -> URL {
        let fm = FileManager.default
        var candidate = folderURL.appendingPathComponent(filename)
        if !reserved.contains(candidate), !fm.fileExists(atPath: candidate.path) {
            return candidate
        }

        let stem = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        for i in 2...9999 {
            let newName = ext.isEmpty ? "\(stem)_\(i)" : "\(stem)_\(i).\(ext)"
            candidate = folderURL.appendingPathComponent(newName)
            if !reserved.contains(candidate), !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }

        // Fallback: add UUID.
        let uuidName = ext.isEmpty ? "\(stem)_\(UUID().uuidString)" : "\(stem)_\(UUID().uuidString).\(ext)"
        return folderURL.appendingPathComponent(uuidName)
    }
}
