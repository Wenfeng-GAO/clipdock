import Foundation
import XCTest
@testable import ClipDock

final class MockPhotoPermissionService: PhotoPermissionServicing {
    var status: PhotoPermissionState = .authorized
    var requestResult: PhotoPermissionState = .authorized

    func currentStatus() -> PhotoPermissionState { status }

    func requestReadWriteAccess() async -> PhotoPermissionState {
        requestResult
    }
}

final class MockExternalStorageService: ExternalStorageServicing {
    var resolvedURL: URL?
    var validateWritableResult: Bool = true
    var saveBookmarkError: Error?
    var resolveError: Error?

    private(set) var savedBookmarks: [URL] = []

    func saveFolderBookmark(_ folderURL: URL) throws {
        if let saveBookmarkError { throw saveBookmarkError }
        savedBookmarks.append(folderURL)
        resolvedURL = folderURL
    }

    func resolveSavedFolderURL() throws -> URL? {
        if let resolveError { throw resolveError }
        return resolvedURL
    }

    func validateFolderWritable(_ folderURL: URL) -> Bool {
        validateWritableResult
    }
}

final class MockVideoLibraryService: VideoLibraryServicing {
    var fetchVideosResult: [VideoAssetSummary] = []
    private(set) var fetchVideosCallCount = 0
    var fetchVideosDelayNanoseconds: UInt64 = 0

    private(set) var fetchSizesCalls: [[String]] = []
    var fetchSizesResult: [String: Int64] = [:]

    private(set) var fetchCloudEstimatesCalls: [[String]] = []
    var fetchCloudEstimatesResult: [String: VideoCloudEstimate] = [:]

    func fetchVideosSortedByDate(limit: Int?) async -> [VideoAssetSummary] {
        fetchVideosCallCount += 1
        if fetchVideosDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: fetchVideosDelayNanoseconds)
        }
        return fetchVideosResult
    }

    func fetchVideoFileSizesBytes(assetIDs: [String]) async -> [String : Int64] {
        fetchSizesCalls.append(assetIDs)
        var out: [String: Int64] = [:]
        out.reserveCapacity(assetIDs.count)
        for id in assetIDs {
            if let v = fetchSizesResult[id] {
                out[id] = v
            }
        }
        return out
    }

    func fetchVideoCloudEstimates(assetIDs: [String]) async -> [String: VideoCloudEstimate] {
        fetchCloudEstimatesCalls.append(assetIDs)
        var out: [String: VideoCloudEstimate] = [:]
        out.reserveCapacity(assetIDs.count)
        for id in assetIDs {
            if let estimate = fetchCloudEstimatesResult[id] {
                out[id] = estimate
            }
        }
        return out
    }
}

final class MockVideoMigrationService: VideoMigrating {
    private(set) var migrateCalls: [([String], URL)] = []
    private(set) var retryNumbers: [Int] = []
    var resultToReturn: MigrationRunResult = .init(successes: [], failures: [])
    var progressUpdatesToEmit: [MigrationProgress] = []
    var completionDelayNanoseconds: UInt64 = 0

    func migrateVideoAssetIDs(
        _ assetIDs: [String],
        to targetFolderURL: URL,
        retryNumber: Int,
        progress: @escaping @Sendable (MigrationProgress) -> Void,
        onResult: @escaping @Sendable (MigrationRunResult) -> Void
    ) async {
        migrateCalls.append((assetIDs, targetFolderURL))
        retryNumbers.append(retryNumber)
        if progressUpdatesToEmit.isEmpty {
            progress(.init(completed: assetIDs.count, total: assetIDs.count, currentFilename: nil, isIndeterminate: false))
        } else {
            for update in progressUpdatesToEmit {
                progress(update)
            }
        }
        if completionDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: completionDelayNanoseconds)
        }
        onResult(resultToReturn)
    }
}

final class MockPhotoDeletionService: PhotoDeleting {
    private(set) var deleteCalls: [[String]] = []
    var errorToThrow: Error?

    func deleteAssets(withLocalIDs localIDs: [String]) async throws {
        deleteCalls.append(localIDs)
        if let errorToThrow { throw errorToThrow }
    }
}

final class MockVolumeCapacityReader: VolumeCapacityReading {
    var snapshotByPath: [String: VolumeCapacitySnapshot] = [:]
    var fallback = VolumeCapacitySnapshot()
    private(set) var requestedPaths: [String] = []

    func snapshot(at url: URL) -> VolumeCapacitySnapshot {
        requestedPaths.append(url.path)
        return snapshotByPath[url.path] ?? fallback
    }
}

final class MockLastMigrationSummaryStore: LastMigrationSummaryStoring {
    var stored: LastMigrationSummary?
    private(set) var saveCount = 0

    init(stored: LastMigrationSummary? = nil) {
        self.stored = stored
    }

    func load() -> LastMigrationSummary? { stored }

    func save(_ summary: LastMigrationSummary) {
        saveCount += 1
        stored = summary
    }
}

final class MockHistoryStore: MigrationHistoryStoring {
    var loaded: [MigrationHistoryRecord] = []
    private(set) var appended: [MigrationHistoryRecord] = []

    func load() throws -> [MigrationHistoryRecord] { loaded }

    func append(_ record: MigrationHistoryRecord) throws {
        appended.append(record)
    }

    func clear() throws {}
}

enum TestWait {
    static func until(timeoutSeconds: Double = 2.0, _ condition: @escaping @Sendable () async -> Bool) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 20_000_000) // 20ms
        }
    }
}
