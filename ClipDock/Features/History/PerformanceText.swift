import Foundation

extension MigrationPerformance.Stage {
    var label: String {
        switch self {
        case .prepare: L10n.tr("Prepare originals")
        case .cloud: L10n.tr("Requests with iCloud downloads")
        case .temporaryExport: L10n.tr("Local temporary export")
        case .write: L10n.tr("Copy file data")
        case .verification: L10n.tr("Verify copies")
        case .coordination: L10n.tr("Folder access and file coordination")
        case .other: L10n.tr("Other")
        }
    }
}

extension MigrationPerformance {
    struct Row: Identifiable {
        let label: String
        let value: String
        var id: String { label }
    }

    var attemptLabel: String {
        let attempt = retryNumber == 0 ? L10n.tr("Initial copy") : L10n.tr("Retry %d", retryNumber)
        switch status {
        case .checkpoint: return "\(attempt) · \(L10n.tr("Partial report"))"
        case .stopped: return "\(attempt) · \(L10n.tr("Copy stopped"))"
        case .finished: return attempt
        }
    }

    var durationText: String {
        if elapsedSeconds < 60 { return Self.secondsText(elapsedSeconds) }
        let seconds = Int(elapsedSeconds)
        return String(format: "%d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
    }

    var effectiveSpeedText: String { Self.rate(effectiveMBps) }

    var metrics: [Row] {
        [
            Row(label: L10n.tr("Elapsed time"), value: durationText),
            Row(label: L10n.tr("Effective speed"), value: effectiveSpeedText),
            Row(label: L10n.tr("Copy phase speed"), value: Self.rate(writeMBps)),
            Row(label: L10n.tr("Time spent on failed files"), value: Self.secondsText(failedItemSeconds)),
            Row(label: L10n.tr("Known originals (%d)", knownSourceCount), value: ByteCountText.string(fromBytes: knownSourceBytes)),
            Row(label: L10n.tr("Measured copies"), value: ByteCountText.string(fromBytes: writtenBytes)),
            Row(label: L10n.tr("Verified copies"), value: ByteCountText.string(fromBytes: verifiedBytes)),
            Row(label: L10n.tr("Direct read attempts"), value: String(directCount)),
            Row(label: L10n.tr("Temporary export attempts"), value: String(temporaryCount)),
            Row(label: L10n.tr("iCloud requests"), value: String(cloudRequests))
        ]
    }

    var stages: [Row] {
        let elapsed = elapsedSeconds
        guard elapsed > 0 else { return [] }
        return Stage.allCases.sorted { seconds($0) > seconds($1) }.compactMap { stage in
            let time = seconds(stage)
            guard time > 0 else { return nil }
            let percent = (time / elapsed).formatted(.percent.precision(.fractionLength(0...1)))
            return Row(label: stage.label, value: "\(Self.secondsText(time)) · \(percent)")
        }
    }

    private static func secondsText(_ seconds: Double) -> String {
        if seconds > 0 && seconds < 0.01 { return L10n.tr("<0.01 s") }
        return L10n.tr("%.2f s", seconds)
    }

    private static func rate(_ mbps: Double?) -> String {
        guard let mbps, mbps.isFinite else { return "—" }
        if mbps > 0 && mbps < 0.01 { return "<0.01 MB/s" }
        return L10n.tr("%.2f MB/s", mbps)
    }
}
