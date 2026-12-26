import Foundation

struct MigrationHistoryItem: Codable, Hashable {
    enum Status: String, Codable {
        case success
        case failure
    }

    var assetID: String
    var status: Status
    var destinationRelativePath: String?
    var bytes: Int64?
    var errorMessage: String?
    var displayName: String?
    var stage: String?
    var expectedBytes: Int64?
}

struct MigrationHistoryRecord: Codable, Identifiable, Hashable {
    var id: UUID
    var startedAt: Date
    var finishedAt: Date
    var targetFolderPath: String
    var successes: Int
    var failures: Int
    var items: [MigrationHistoryItem]
    var requestedCount: Int?
    var appVersion: String?
    var systemVersion: String?
    var performance: MigrationPerformance?
    var pendingAssetIDs: [String]?
    var destinationIssue: String?
    var verifiedAssetIDs: [String]?

    var unfinishedAssetIDs: Set<String> {
        let failed = items.filter { $0.status == .failure }.map(\.assetID)
        let verified = items.filter { $0.status == .success }.map(\.assetID)
        return Set(failed).union(pendingAssetIDs ?? []).subtracting(verified)
    }

    var total: Int { successes + failures }

    var successRateText: String {
        guard total > 0 else { return "—" }
        return (Double(successes) / Double(total)).formatted(.percent.precision(.fractionLength(0...1)))
    }
}

extension MigrationHistoryRecord {
    var errorReport: String {
        var lines = [
            ["ClipDock", appVersion, systemVersion].compactMap { $0 }.joined(separator: " · "),
            "\(startedAt.ISO8601Format()) – \(finishedAt.ISO8601Format())",
            "\(L10n.tr("Succeeded")): \(successes)  \(L10n.tr("Failed")): \(failures)"
        ]
        if let performance {
            if let requestedCount {
                lines.append("\(L10n.tr("Selected Videos")): \(requestedCount)")
            }
            lines.append(performance.attemptLabel)
            lines.append("\(L10n.tr("Success rate of processed files")): \(successRateText)")
            lines.append(contentsOf: performance.metrics.map { "\($0.label): \($0.value)" })
            lines.append(contentsOf: performance.stages.map { "\($0.label): \($0.value)" })
            if performance.wallSeconds != nil {
                lines.append(L10n.tr("Stage percentages use cumulative work time. Parallel tasks overlap."))
            }
        }
        if let destinationIssue { lines.append(destinationIssue) }
        if let pendingAssetIDs {
            lines.append(L10n.tr("%d videos not started", pendingAssetIDs.count))
        }
        for item in items where item.status == .failure {
            let name = item.displayName == item.assetID ? nil : item.displayName
            lines.append([name, item.stage, item.errorMessage].compactMap { $0 }.joined(separator: " · "))
        }
        return lines.joined(separator: "\n")
    }

    static func begin(target: URL, requestedCount: Int) -> Self {
        let now = Date()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return Self(
            id: UUID(), startedAt: now, finishedAt: now, targetFolderPath: target.lastPathComponent,
            successes: 0, failures: 0, items: [], requestedCount: requestedCount,
            appVersion: "\(version) (\(build))", systemVersion: ProcessInfo.processInfo.operatingSystemVersionString
        )
    }

    /// Only the current attempt contributes to its metrics and failure details.
    func recording(_ result: MigrationRunResult, performance: MigrationPerformance) -> Self {
        var record = self
        record.performance = performance
        record.pendingAssetIDs = result.pendingAssetIDs.isEmpty ? nil : result.pendingAssetIDs
        record.destinationIssue = result.destinationIssue
        if result.destinationIssue != nil || !result.pendingAssetIDs.isEmpty {
            record.verifiedAssetIDs = result.successes.map(\.assetID)
        }
        record.finishedAt = Date()
        record.successes = result.successCount
        record.items = result.failures.map { error in
            MigrationHistoryItem(
                assetID: error.assetID, status: .failure, errorMessage: error.message,
                displayName: error.displayName, stage: error.stage
            )
        }
        for mismatch in result.sizeMismatches {
            let message = mismatch.fileWasMissing
                ? L10n.tr("Copy missing or unreadable. Expected %lld bytes.", mismatch.expectedBytes)
                : L10n.tr("Expected %lld bytes, found %lld bytes.", mismatch.expectedBytes, mismatch.actualBytes)
            record.items.append(MigrationHistoryItem(
                assetID: mismatch.assetID, status: .failure,
                destinationRelativePath: mismatch.destinationURL.lastPathComponent,
                bytes: mismatch.fileWasMissing ? nil : mismatch.actualBytes, errorMessage: message,
                displayName: mismatch.displayName, stage: "sizeVerification", expectedBytes: mismatch.expectedBytes
            ))
        }
        record.failures = record.items.count
        return record
    }
}
