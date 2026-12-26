import Foundation
import os

/// One invocation of the migration service. A retry measures only the resubmitted files.
struct MigrationPerformance: Codable, Hashable, Sendable {
    enum Stage: String, CaseIterable {
        case prepare, cloud, temporaryExport, write, verification, coordination, other
    }

    enum Status: String, Codable {
        case checkpoint, stopped, finished
    }

    let retryNumber: Int
    var status: Status = .checkpoint
    var secondsByStage: [String: Double] = [:]
    var knownSourceBytes: Int64 = 0
    var knownSourceCount = 0
    var verifiedBytes: Int64 = 0
    var writtenBytes: Int64 = 0
    var failedItemSeconds: Double = 0
    var directCount = 0
    var temporaryCount = 0
    var cloudRequests = 0

    /// Older serial reports stored only the sum of the stages.
    var wallSeconds: Double?
    var workSeconds: Double { secondsByStage.values.reduce(0, +) }
    var elapsedSeconds: Double { wallSeconds ?? workSeconds }

    func seconds(_ stage: Stage) -> Double {
        secondsByStage[stage.rawValue, default: 0]
    }

    var effectiveMBps: Double? {
        guard elapsedSeconds > 0 else { return nil }
        return Double(verifiedBytes) / 1_000_000 / elapsedSeconds
    }

    var writeMBps: Double? {
        guard seconds(.write) > 0, writtenBytes > 0 else { return nil }
        return Double(writtenBytes) / 1_000_000 / seconds(.write)
    }
}

/// A worker owns one clock. Only the group parent combines completed snapshots.
/// Pausing a clock excludes queue waits from stage totals without stopping wall time.
final class MigrationProfiler {
    private var metrics: MigrationPerformance
    private var stage: MigrationPerformance.Stage? = .other
    private let started: ContinuousClock.Instant
    private let now: () -> ContinuousClock.Instant
    private var lastTransition: ContinuousClock.Instant
    private var lastCheckpoint: ContinuousClock.Instant
    private var itemStart: ContinuousClock.Instant?

    init(retryNumber: Int = 0, now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.now = now
        let start = now()
        started = start
        lastTransition = start
        lastCheckpoint = start
        metrics = MigrationPerformance(retryNumber: retryNumber)
    }

    private func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    func beginItem() {
        enter(.prepare)
        itemStart = lastTransition
    }

    func enter(_ next: MigrationPerformance.Stage?) {
        let instant = now()
        if let stage {
            metrics.secondsByStage[stage.rawValue, default: 0] += seconds(lastTransition.duration(to: instant))
        }
        stage = next
        lastTransition = instant
    }

    /// PhotoKit reports download progress on its own queue. Attribute the full request
    /// once, even when the first progress callback arrives late or the download fails.
    func photoRequest<T>(
        _ localStage: MigrationPerformance.Stage,
        operation: (_ progress: @escaping @Sendable (Double) -> Void) async throws -> T
    ) async rethrows -> T {
        let downloaded = OSAllocatedUnfairLock(initialState: false)
        enter(localStage)
        defer {
            if downloaded.withLock({ $0 }) {
                stage = .cloud
                metrics.cloudRequests += 1
            }
            enter(.other)
        }
        return try await operation { fraction in
            // Local originals can also get a single 100% callback. Only count
            // requests with observed intermediate progress as cloud activity.
            if fraction > 0 && fraction < 1 {
                downloaded.withLock { $0 = true }
            }
        }
    }

    func recordPath(temporary: Bool) {
        if temporary {
            metrics.temporaryCount += 1
        } else {
            metrics.directCount += 1
        }
    }

    func recordWrite(bytes: Int64) {
        metrics.writtenBytes += bytes
    }

    func recordOutcome(_ file: MigrationFileSnapshot) {
        enter(.other)
        if file.expectedBytes > 0 {
            metrics.knownSourceCount += 1
            metrics.knownSourceBytes += file.expectedBytes
        }
        if file.status.isVerified {
            metrics.verifiedBytes += file.actualBytes ?? 0
        } else if let itemStart {
            // A separate view of the same timeline, never added to elapsedSeconds.
            metrics.failedItemSeconds += seconds(itemStart.duration(to: lastTransition))
        }
        itemStart = nil
    }

    func include(_ item: MigrationPerformance) {
        for (stage, duration) in item.secondsByStage {
            metrics.secondsByStage[stage, default: 0] += duration
        }
        metrics.knownSourceBytes += item.knownSourceBytes
        metrics.knownSourceCount += item.knownSourceCount
        metrics.verifiedBytes += item.verifiedBytes
        metrics.writtenBytes += item.writtenBytes
        metrics.failedItemSeconds += item.failedItemSeconds
        metrics.directCount += item.directCount
        metrics.temporaryCount += item.temporaryCount
        metrics.cloudRequests += item.cloudRequests
    }

    var checkpointDue: Bool { lastCheckpoint.duration(to: now()) >= .seconds(30) }

    func snapshot(_ status: MigrationPerformance.Status) -> MigrationPerformance {
        enter(.other)
        lastCheckpoint = lastTransition
        metrics.wallSeconds = seconds(started.duration(to: lastTransition))
        metrics.status = status
        return metrics
    }
}
