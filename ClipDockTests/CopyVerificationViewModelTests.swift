import XCTest
@testable import ClipDock

@MainActor
final class CopyVerificationViewModelTests: XCTestCase {
    func testDeletableSetDeletesOnlyVerifiedItems() async throws {
        let deletion = MockPhotoDeletionService()
        let vm = makeViewModel(deletion: deletion)
        vm.permissionState = .authorized
        vm.copyItems = [
            CopyItemState(assetID: "A", displayName: "a.mov", expectedBytes: 100, actualBytes: 100, destinationURL: URL(fileURLWithPath: "/tmp/a.mov"), status: .verified),
            CopyItemState(assetID: "B", displayName: "b.mov", expectedBytes: 999, actualBytes: 10, destinationURL: URL(fileURLWithPath: "/tmp/b.mov"), status: .mismatch(expected: 999, actual: 10)),
            CopyItemState(assetID: "C", displayName: "c.mov", expectedBytes: 50, actualBytes: 50, destinationURL: URL(fileURLWithPath: "/tmp/c.mov"), status: .verified),
            CopyItemState(assetID: "D", displayName: "d.mov", expectedBytes: 8, status: .failed("export failed")),
        ]

        XCTAssertTrue(vm.isDeleteEnabled)
        XCTAssertEqual(vm.deletableAssetIDs, ["A", "C"])
        XCTAssertEqual(vm.copyEligibility.deletableBytes, 150)

        vm.deleteMigratedOriginals()

        await TestWait.until { @MainActor in
            vm.deletionResultModel != nil
        }

        let calls = deletion.deleteCalls
        let model = vm.deletionResultModel
        let snapshot = try XCTUnwrap(model).snapshot
        XCTAssertEqual(calls, [["A", "C"]])
        XCTAssertEqual(snapshot.copiedCount, 3)
        XCTAssertEqual(snapshot.verifiedMatchCount, 2)
        XCTAssertEqual(snapshot.verifiedTotalCount, 3)
        XCTAssertEqual(snapshot.pendingReleaseBytes, 150)
    }

    func testDeleteDisabledBeforeVerificationComplete() {
        let deletion = MockPhotoDeletionService()
        let vm = makeViewModel(deletion: deletion)
        vm.permissionState = .authorized
        vm.copyItems = [
            CopyItemState(assetID: "A", expectedBytes: 100, actualBytes: 100, status: .verified),
            CopyItemState(assetID: "B", expectedBytes: 20, status: .copying),
        ]

        XCTAssertFalse(vm.copyEligibility.isVerificationComplete)
        XCTAssertFalse(vm.isDeleteEnabled)
        XCTAssertTrue(vm.deletableAssetIDs.isEmpty)
        XCTAssertEqual(
            vm.deleteOriginalsButtonTitle,
            L10n.tr("Delete originals (available after verification)")
        )

        vm.isMigrating = true
        XCTAssertFalse(vm.isDeleteEnabled)
        XCTAssertEqual(
            vm.deleteOriginalsButtonTitle,
            L10n.tr("Delete originals (available after verification)")
        )
        vm.isMigrating = false

        vm.deleteMigratedOriginals()
        vm.promptDeleteMigratedOriginals()

        XCTAssertTrue(deletion.deleteCalls.isEmpty)
        XCTAssertFalse(vm.isShowingDeleteConfirm)
    }

    func testRecopyTargetsOnlyMismatches() async {
        let migration = MockVideoMigrationService()
        let vm = makeViewModel(migration: migration)
        vm.permissionState = .authorized
        vm.isFolderWritable = true
        vm.selectedFolderURL = URL(fileURLWithPath: "/tmp/clipdock-recopy")
        vm.copyItems = [
            CopyItemState(assetID: "A", displayName: "a.mov", expectedBytes: 10, actualBytes: 10, destinationURL: URL(fileURLWithPath: "/tmp/a.mov"), status: .verified),
            CopyItemState(assetID: "B", displayName: "b.mov", expectedBytes: 20, actualBytes: 4, destinationURL: URL(fileURLWithPath: "/tmp/b.mov"), status: .mismatch(expected: 20, actual: 4)),
            CopyItemState(assetID: "C", displayName: "c.mov", expectedBytes: 8, status: .pending),
        ]

        vm.recopyMismatchedFiles(assetIDs: ["A"])
        XCTAssertTrue(migration.migrateCalls.isEmpty)

        vm.recopyMismatchedFiles(assetIDs: ["A", "B", "Z"])

        await TestWait.until { @MainActor in
            !migration.migrateCalls.isEmpty
        }

        XCTAssertEqual(migration.migrateCalls.map(\.0), [["B"]])
        XCTAssertEqual(migration.migrateCalls.map(\.1), [URL(fileURLWithPath: "/tmp/clipdock-recopy")])
    }

    func testRetryKeepsVerifiedFilesAndOnlyResubmitsFailures() async throws {
        let migration = MockVideoMigrationService()
        let vm = makeViewModel(migration: migration)
        let folder = FileManager.default.temporaryDirectory
        vm.permissionState = .authorized
        vm.isFolderWritable = true
        vm.selectedFolderURL = folder
        vm.videos = ["a", "b", "c", "d"].map {
            VideoAssetSummary(id: $0, creationDate: Date(), duration: 1, pixelWidth: 1, pixelHeight: 1)
        }
        vm.selectAllScannedVideos()
        migration.resultToReturn = MigrationRunResult(
            successes: [.init(assetID: "a", destinationURL: folder.appendingPathComponent("a.mov"), bytes: 4)],
            failures: [
                .init(assetID: "b", message: "network", displayName: "IMG_001.MOV"),
                .init(assetID: "d", message: "drive"),
            ],
            sizeMismatches: [.init(
                assetID: "c", destinationURL: folder.appendingPathComponent("c.mov"),
                expectedBytes: 8, actualBytes: 0, fileWasMissing: true
            )]
        )
        vm.startMigration()
        await TestWait.until { @MainActor in !vm.isMigrating }
        XCTAssertEqual(vm.deletableAssetIDs, ["a"])
        XCTAssertEqual(vm.lastMigrationResult?.failures.first?.displayName, "IMG_001.MOV")
        XCTAssertEqual(vm.lastMigrationResult?.sizeMismatches.first?.fileWasMissing, true)

        migration.resultToReturn = MigrationRunResult(
            successes: [.init(assetID: "b", destinationURL: folder.appendingPathComponent("b.mov"), bytes: 9)],
            failures: [.init(assetID: "d", message: "still offline")]
        )
        let retry = MigrationHistoryRecord.begin(target: folder, requestedCount: 2)
        migration.resultToReturn.report = retry.recording(
            migration.resultToReturn,
            performance: MigrationPerformance(retryNumber: 1, status: .finished, verifiedBytes: 9)
        )
        vm.retryFailedFiles()
        vm.retryFailedFiles()
        XCTAssertFalse(vm.isDeleteEnabled)
        await TestWait.until { @MainActor in !vm.isMigrating }
        XCTAssertEqual(migration.migrateCalls.map(\.0), [["a", "b", "c", "d"], ["b", "d"]])
        XCTAssertEqual(migration.retryNumbers, [0, 1])
        XCTAssertEqual(vm.latestAttempt?.total, 2)
        XCTAssertEqual(vm.latestAttempt?.performance?.verifiedBytes, 9)
        let batch = try XCTUnwrap(vm.lastMigrationResult)
        XCTAssertEqual(batch.totalCount, 4)
        XCTAssertEqual(batch.successes.map(\.assetID), ["a", "b"])
        XCTAssertEqual(batch.sizeMismatches.map(\.assetID), ["c"])
        XCTAssertEqual(batch.failures.map(\.message), ["still offline"])
        XCTAssertEqual(vm.deletableAssetIDs, ["a", "b"])
        XCTAssertEqual(vm.copyEligibility.deletableBytes, 13)
        XCTAssertEqual(vm.alertMessage, L10n.tr("Migration completed with failures: %d success, %d failed.", 2, 1))
        vm.postponeOriginalDeletion()
        XCTAssertFalse(vm.shouldShowMigrationSession)
        XCTAssertEqual(vm.selectedVideoIDs, ["c", "d"])
    }

    func testStoppingReceivesReportWithoutReenablingDeletionFromLateResults() async {
        let migration = MockVideoMigrationService()
        let vm = makeViewModel(migration: migration)
        let folder = FileManager.default.temporaryDirectory
        vm.permissionState = .authorized
        vm.selectedFolderURL = folder
        vm.isFolderWritable = true
        vm.videos = ["a", "b"].map {
            VideoAssetSummary(id: $0, creationDate: Date(), duration: 1, pixelWidth: 1, pixelHeight: 1)
        }
        vm.selectAllScannedVideos()
        migration.completionDelayNanoseconds = 500_000_000
        migration.resultToReturn = MigrationRunResult(
            successes: [.init(assetID: "a", destinationURL: folder.appendingPathComponent("a.mov"), bytes: 7)],
            failures: []
        )
        let stopped = MigrationHistoryRecord.begin(target: folder, requestedCount: 2)
        migration.resultToReturn.report = stopped.recording(
            migration.resultToReturn,
            performance: MigrationPerformance(retryNumber: 0, status: .stopped, verifiedBytes: 7)
        )
        vm.startMigration()
        await TestWait.until { @MainActor in vm.migrationProgress?.completed == 2 }
        vm.stopMigration()
        await TestWait.until { @MainActor in vm.latestAttempt != nil }
        XCTAssertEqual(vm.latestAttempt?.id, stopped.id)
        XCTAssertEqual(vm.latestAttempt?.performance?.status, .stopped)
        XCTAssertEqual(vm.copyItems.map(\.status), [.pending, .pending])
        XCTAssertFalse(vm.isDeleteEnabled)
    }

    func testLocalVideosGoFirstAndCancelledPrefetchReturnsToPending() async {
        let library = MockVideoLibraryService()
        let migration = MockVideoMigrationService()
        let ids = ["cloud", "local", "other"]
        library.fetchVideosResult = ids.enumerated().map { index, id in
            VideoAssetSummary(id: id, creationDate: Date(timeIntervalSince1970: Double(10 - index)),
                              duration: 1, pixelWidth: 1, pixelHeight: 1)
        }
        library.fetchSizesResult = ["local": 1, "other": 2]
        library.fetchCloudEstimatesResult = ["cloud": .init(isCloudOnly: true, estimatedByteCount: 3)]
        let vm = HomeViewModel(videoLibraryService: library, videoMigrationService: migration)
        vm.permissionState = .authorized
        vm.selectedFolderURL = FileManager.default.temporaryDirectory
        vm.isFolderWritable = true
        vm.scanVideos()
        await TestWait.until { @MainActor in vm.hasCompletedScan }
        vm.selectAllScannedVideos()
        migration.progressUpdatesToEmit = [.init(
            completed: 0, total: 3, currentFilename: "cloud", isIndeterminate: true,
            files: [.init(assetID: "cloud", displayName: "cloud", expectedBytes: 3,
                          actualBytes: nil, destinationURL: nil, status: .copying)]
        )]
        migration.resultToReturn = .init(
            successes: [], failures: [.init(assetID: "local", message: "lost")],
            pendingAssetIDs: ["other", "cloud"], destinationIssue: "lost"
        )
        vm.startMigration()
        await TestWait.until { @MainActor in !vm.isMigrating }
        XCTAssertEqual(migration.migrateCalls.first?.0, ["local", "other", "cloud"])
        XCTAssertEqual(vm.copyItems.map(\.status), [.pending, .failed("lost"), .pending])
        XCTAssertFalse(vm.isDeleteEnabled)
    }

    func testLostDriveKeepsTheQueueForRelaunchAndExcludesVerifiedFromRetry() async throws {
        let migration = MockVideoMigrationService()
        let deletion = MockPhotoDeletionService()
        let vm = makeViewModel(migration: migration, deletion: deletion)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        vm.permissionState = .authorized
        vm.isFolderWritable = true
        vm.selectedFolderURL = folder
        vm.videos = ["ok", "failed", "pending", "gone"].map {
            VideoAssetSummary(id: $0, creationDate: .now, duration: 1, pixelWidth: 1, pixelHeight: 1)
        }
        vm.selectAllScannedVideos()
        let result = MigrationRunResult(
            successes: [.init(assetID: "ok", destinationURL: folder.appendingPathComponent("ok.mov"), bytes: 10)],
            failures: [.init(assetID: "failed", message: "missing")],
            pendingAssetIDs: ["pending", "gone"], destinationIssue: "drive unavailable"
        )
        migration.resultToReturn = result
        vm.startMigration()
        await TestWait.until { @MainActor in !vm.isMigrating }
        XCTAssertFalse(vm.isFolderWritable)
        XCTAssertTrue(vm.alertMessage?.contains("drive unavailable") == true)
        XCTAssertEqual(vm.copyItems.map(\.status), [.verified, .failed("missing"), .pending, .pending])
        XCTAssertFalse(vm.isDeleteEnabled)
        vm.deleteMigratedOriginals()
        XCTAssertTrue(deletion.deleteCalls.isEmpty)
        vm.postponeOriginalDeletion()
        XCTAssertEqual(vm.selectedVideoIDs, ["failed", "pending", "gone"])

        let attempt = MigrationHistoryRecord.begin(target: folder, requestedCount: 4)
        let report = attempt.recording(result, performance: MigrationProfiler().snapshot(.stopped))
        try MigrationHistoryStore(directory: folder).append(report)
        let saved = try XCTUnwrap(MigrationHistoryStore(directory: folder).load().first)
        XCTAssertEqual(saved.pendingAssetIDs, ["pending", "gone"])
        XCTAssertEqual(saved.failures, 1)
        XCTAssertEqual(saved.unfinishedAssetIDs, ["failed", "pending", "gone"])
        XCTAssertTrue(saved.errorReport.contains(L10n.tr("%d videos not started", 2)))
        let fresh = makeViewModel(migration: migration)
        fresh.permissionState = .limited
        fresh.videos = Array(vm.videos.dropLast())
        fresh.selectedVideoIDs = ["ok"]
        XCTAssertTrue(fresh.selectUnfinished(saved))
        XCTAssertEqual(fresh.selectedVideoIDs, ["failed", "pending"])
        XCTAssertFalse(fresh.isDeleteEnabled)
        XCTAssertEqual(fresh.alertMessage, L10n.tr("%d selected, %d no longer accessible in Photos.", 2, 1))
        XCTAssertEqual(migration.migrateCalls.count, 1)
    }

    func testCopyingSubtitleUsesInjectedClockAndResetsOnRecopy() {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
        let now: @Sendable () -> Date = { clock.date }
        let vm = makeViewModel(now: now)
        vm.permissionState = .authorized
        vm.isFolderWritable = true
        vm.selectedFolderURL = URL(fileURLWithPath: "/tmp/clipdock-clock")
        vm.videos = [
            VideoAssetSummary(id: "A", creationDate: clock.date, duration: 1, pixelWidth: 1, pixelHeight: 1),
            VideoAssetSummary(id: "B", creationDate: clock.date, duration: 1, pixelWidth: 1, pixelHeight: 1),
        ]
        vm.selectedVideoIDs = ["A", "B"]

        vm.startMigration()
        vm.copyItems = [
            CopyItemState(assetID: "A", displayName: "a.mov", expectedBytes: 8_600_000_000, actualBytes: 8_600_000_000, status: .verified),
            CopyItemState(assetID: "B", displayName: "b.mov", expectedBytes: 4_800_000_000, status: .pending),
        ]

        let copied = ByteCountText.string(fromBytes: 8_600_000_000)
        let total = ByteCountText.string(fromBytes: 13_400_000_000)
        let ratio = "\(copied) / \(total)"
        XCTAssertEqual(vm.copyingByteSubtitle, ratio)

        clock.date = clock.date.addingTimeInterval(120)
        let remaining = CopyTimeEstimator.remainingSeconds(
            copiedBytes: 8_600_000_000,
            totalBytes: 13_400_000_000,
            elapsed: 120
        )
        XCTAssertEqual(vm.copyingByteSubtitle, "\(ratio) · \(CopyTimeEstimator.minutesText(remaining ?? -1))")
        XCTAssertEqual(CopyTimeEstimator.minutesText(remaining ?? -1), L10n.tr("About %d min", 2))

        vm.stopMigration()
        vm.copyItems = [
            CopyItemState(assetID: "A", displayName: "a.mov", expectedBytes: 8_600_000_000, actualBytes: 8_600_000_000, status: .verified),
            CopyItemState(
                assetID: "B",
                displayName: "b.mov",
                expectedBytes: 4_800_000_000,
                actualBytes: 10,
                destinationURL: URL(fileURLWithPath: "/tmp/clipdock-clock/b.mov"),
                status: .mismatch(expected: 4_800_000_000, actual: 10)
            ),
        ]
        clock.date = clock.date.addingTimeInterval(30)
        vm.recopyMismatchedFiles()

        let recopied = ByteCountText.string(fromBytes: 8_600_000_000)
        let recopiedTotal = ByteCountText.string(fromBytes: 13_400_000_000)
        XCTAssertEqual(vm.copyingByteSubtitle, "\(recopied) / \(recopiedTotal)")
    }

    private func makeViewModel(
        migration: MockVideoMigrationService = MockVideoMigrationService(),
        deletion: MockPhotoDeletionService = MockPhotoDeletionService(),
        now: @escaping @Sendable () -> Date = Date.init
    ) -> HomeViewModel {
        HomeViewModel(
            photoPermissionService: MockPhotoPermissionService(),
            externalStorageService: MockExternalStorageService(),
            videoLibraryService: MockVideoLibraryService(),
            videoMigrationService: migration,
            photoDeletionService: deletion,
            now: now
        )
    }
}

private final class MutableClock: @unchecked Sendable {
    var date: Date
    init(_ date: Date) { self.date = date }
}
