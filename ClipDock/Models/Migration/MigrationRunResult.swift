import Foundation

struct MigrationItemSuccess: Sendable, Hashable {
    let assetID: String
    let destinationURL: URL
    let bytes: Int64
    /// Source `PHAssetResource` size used for the size check. Nil for results recorded before size verification.
    var sourceBytes: Int64? = nil
}

struct MigrationSizeMismatch: Sendable, Hashable {
    let assetID: String
    let destinationURL: URL
    let expectedBytes: Int64
    let actualBytes: Int64
    /// True when the destination file was missing, so `actualBytes` is not a measured size.
    let fileWasMissing: Bool
    var displayName: String? = nil
}

struct MigrationItemFailure: Sendable, Hashable {
    let assetID: String
    let message: String
    var displayName: String? = nil
    var stage: String? = nil
}

struct MigrationRunResult: Sendable {
    var successes: [MigrationItemSuccess]
    var failures: [MigrationItemFailure]
    /// Copied files whose destination size did not match the source. These are never deleted.
    var sizeMismatches: [MigrationSizeMismatch] = []
    var historySaveError: String? = nil
    var report: MigrationHistoryRecord? = nil
    /// Queued originals that were never attempted after losing the destination.
    var pendingAssetIDs: [String] = []
    var destinationIssue: String? = nil

    var successCount: Int { successes.count }
    var failureCount: Int { failures.count }
    var totalCount: Int { successCount + failureCount + sizeMismatches.count }
}
