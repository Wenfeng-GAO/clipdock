import XCTest
@testable import ClipDock

final class MigrationHistoryStoreTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testAppendAndLoadHonorsMaxRecords() throws {
        let store = MigrationHistoryStore(maxRecords: 3, directory: directory)

        func record(_ n: Int) -> MigrationHistoryRecord {
            MigrationHistoryRecord(
                id: UUID(),
                startedAt: Date(timeIntervalSince1970: TimeInterval(n)),
                finishedAt: Date(timeIntervalSince1970: TimeInterval(n + 1)),
                targetFolderPath: "target-\(n)",
                successes: n,
                failures: 0,
                items: []
            )
        }

        try store.append(record(1))
        try store.append(record(2))
        try store.append(record(3))
        try store.append(record(4))

        let loaded = try store.load()
        XCTAssertEqual(loaded.count, 3)
        XCTAssertEqual(loaded[0].targetFolderPath, "target-4")
        XCTAssertEqual(loaded[1].targetFolderPath, "target-3")
        XCTAssertEqual(loaded[2].targetFolderPath, "target-2")
    }

    func testPartialRunSurvivesReopenAndRetryPreservesOriginalErrors() throws {
        let store = MigrationHistoryStore(directory: directory)
        let target = directory.appendingPathComponent("Drive")
        let attempt = MigrationHistoryRecord.begin(target: target, requestedCount: 4)
        let message = VideoMigrationError.exportFailed("PHPhotosErrorDomain (3169)").localizedDescription
        var result = MigrationRunResult(successes: [], failures: [
            .init(assetID: "asset-A", message: message, displayName: "IMG_001.MOV", stage: "sourceRead")
        ])
        let profiler = MigrationProfiler()
        try store.append(attempt.recording(result, performance: profiler.snapshot(.checkpoint)))
        let partial = try XCTUnwrap(MigrationHistoryStore(directory: directory).load().first)
        XCTAssertEqual(partial.performance?.status, .checkpoint)
        XCTAssertEqual(partial.total, 1)
        XCTAssertEqual(partial.requestedCount, 4)
        XCTAssertEqual(partial.targetFolderPath, "Drive")
        XCTAssertEqual(partial.items.first?.errorMessage, message)
        XCTAssertNotNil(partial.systemVersion)
        XCTAssertNotNil(partial.appVersion)

        result.sizeMismatches = [
            .init(assetID: "asset-B", destinationURL: target.appendingPathComponent("B.mov"),
                  expectedBytes: 6_000_000_000, actualBytes: 32, fileWasMissing: false, displayName: "B.mov"),
            .init(assetID: "asset-C", destinationURL: target.appendingPathComponent("C.mov"),
                  expectedBytes: 80, actualBytes: 0, fileWasMissing: true, displayName: "C.mov")
        ]
        result.successes = [.init(assetID: "asset-D", destinationURL: target.appendingPathComponent("D.mov"), bytes: 1)]
        try store.append(attempt.recording(result, performance: profiler.snapshot(.finished)))
        let retry = MigrationHistoryRecord.begin(target: target, requestedCount: 1)
        let retryResult = MigrationRunResult(successes: result.successes, failures: [])
        let retryMetrics = MigrationPerformance(retryNumber: 1, status: .finished, secondsByStage: ["write": 1], verifiedBytes: 1)
        try store.append(retry.recording(retryResult, performance: retryMetrics))
        let records = try MigrationHistoryStore(directory: directory).load()
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records.first?.id, retry.id)
        XCTAssertEqual(records.first?.performance?.retryNumber, 1)
        XCTAssertEqual(records.first?.failures, 0)
        let record = try XCTUnwrap(records.last)
        XCTAssertEqual(record.performance?.status, .finished)
        XCTAssertEqual(record.id, attempt.id)
        XCTAssertEqual(record.failures, 3)
        XCTAssertEqual(record.successes, 1)
        XCTAssertNil(record.pendingAssetIDs)
        XCTAssertEqual(record.unfinishedAssetIDs, ["asset-A", "asset-B", "asset-C"])
        XCTAssertEqual(record.items.map(\.stage), ["sourceRead", "sizeVerification", "sizeVerification"])
        XCTAssertEqual(record.items[1].expectedBytes, 6_000_000_000)
        XCTAssertEqual(record.items[1].bytes, 32)
        XCTAssertNil(record.items[2].bytes)
        XCTAssertTrue(record.errorReport.contains("IMG_001.MOV"))
        XCTAssertTrue(record.errorReport.contains("PHPhotosErrorDomain (3169)"))
        XCTAssertTrue(record.errorReport.contains(L10n.tr("Copy missing or unreadable. Expected %lld bytes.", Int64(80))))
        XCTAssertFalse(record.errorReport.contains("asset-A"))
        XCTAssertFalse(record.errorReport.contains(directory.path))
    }

    func testBatchFolderErrorSavedByMigrationServiceBeforeCallback() async throws {
        let store = MigrationHistoryStore(directory: directory)
        let service = VideoMigrationService(historyStore: store)
        let unavailable = directory.appendingPathComponent("missing")
        let ids = ["A", "B", "C"]
        let callback = expectation(description: "received batch failure")
        await service.migrateVideoAssetIDs(ids, to: unavailable, progress: { _ in }) { result in
            XCTAssertEqual(result.failureCount, 3)
            XCTAssertNil(result.historySaveError)
            do {
                let record = try XCTUnwrap(store.load().first)
                XCTAssertEqual(record.id, result.report?.id)
                XCTAssertEqual(record.performance?.status, .finished)
                XCTAssertEqual(record.performance?.verifiedBytes, 0)
                XCTAssertNil(record.performance?.writeMBps)
                XCTAssertEqual(record.successes, 0)
                XCTAssertEqual(record.failures, 3)
                XCTAssertNotNil(record.destinationIssue)
                XCTAssertEqual(record.unfinishedAssetIDs, Set(ids))
                XCTAssertEqual(record.items.map(\.assetID), ids)
                XCTAssertEqual(record.items.map(\.errorMessage), result.failures.map(\.message))
                XCTAssertTrue(record.items.allSatisfy { $0.stage == "folderAccess" || $0.stage == "driveWrite" })
            } catch {
                XCTFail("Reading saved failures: \(error)")
            }
            callback.fulfill()
        }
        await fulfillment(of: [callback], timeout: 2)
    }

    func testLegacyHistoryRetainedAndCorruptFileIsNotOverwritten() throws {
        let url = directory.appendingPathComponent("migration_history.json")
        let legacy = """
        [{"id":"981F8D83-9361-4208-A1BE-F5B9B3F17FE1","startedAt":"2026-02-12T13:53:46Z",
        "finishedAt":"2026-02-12T13:54:00Z","targetFolderPath":"Drive","successes":1,
        "failures":0,"items":[{"assetID":"old","status":"success","bytes":10}]}]
        """
        try Data(legacy.utf8).write(to: url)
        let store = MigrationHistoryStore(directory: directory)
        let attempt = MigrationHistoryRecord.begin(target: directory, requestedCount: 1)
        let failed = MigrationRunResult(successes: [], failures: [.init(assetID: "new", message: "error")])
        let record = attempt.recording(failed, performance: MigrationProfiler().snapshot(.finished))
        try store.append(record)
        XCTAssertEqual(try store.load().flatMap(\.items).map(\.assetID), ["new", "old"])
        XCTAssertNil(try store.load().last?.performance)
        XCTAssertEqual(try store.load().last?.unfinishedAssetIDs, [])

        let damaged = Data("[".utf8)
        try damaged.write(to: url)
        XCTAssertThrowsError(try store.append(record))
        XCTAssertEqual(try Data(contentsOf: url), damaged)
    }

    func testSuccessReportsHaveAnIndependentRetentionLimit() throws {
        let store = MigrationHistoryStore(maxRecords: 2, directory: directory)
        let failed = MigrationRunResult(successes: [], failures: [.init(assetID: "failure", message: "error")])
        let succeeded = MigrationRunResult(successes: [.init(assetID: "ok", destinationURL: directory, bytes: 1)], failures: [])
        for result in [failed, succeeded, succeeded, succeeded] {
            let attempt = MigrationHistoryRecord.begin(target: directory, requestedCount: 1)
            try store.append(attempt.recording(result, performance: MigrationProfiler().snapshot(.finished)))
        }
        XCTAssertEqual(try store.load().map(\.failures), [0, 0, 1])
    }

    func testInterruptedReviewRequiresDistinctIDsAndConsistentLegacyEvidence() throws {
        var earlier = MigrationHistoryRecord.begin(target: directory, requestedCount: 6)
        earlier.finishedAt = .distantPast
        earlier.items = ["unrelated", "a", "b", "c", "d", "e"].map {
            MigrationHistoryItem(assetID: $0, status: .failure)
        }
        earlier.failures = earlier.items.count
        let current = MigrationHistoryRecord.begin(target: directory, requestedCount: 5)
        let result = MigrationRunResult(
            successes: ["a", "c"].map { .init(assetID: $0, destinationURL: directory, bytes: 1) },
            failures: [.init(assetID: "b", message: "full")],
            pendingAssetIDs: ["d", "e"], destinationIssue: "full"
        )
        let store = MigrationHistoryStore(directory: directory)
        try store.append(current.recording(
            result, performance: MigrationPerformance(retryNumber: 0, status: .stopped, verifiedBytes: 2)
        ))
        var saved = try XCTUnwrap(store.load().first)
        XCTAssertEqual(CopyReview(record: saved, history: [])?.assetIDs, ["a", "c"])
        XCTAssertEqual(saved.unfinishedAssetIDs, ["b", "d", "e"])
        saved.verifiedAssetIDs = ["a", "a"]
        XCTAssertNil(CopyReview(record: saved, history: []))
        saved.verifiedAssetIDs = ["a", "d"]
        XCTAssertNil(CopyReview(record: saved, history: []))
        saved.verifiedAssetIDs = nil
        XCTAssertNil(CopyReview(record: saved, history: []))
        XCTAssertEqual(CopyReview(record: saved, history: [earlier])?.assetIDs, ["a", "c"])
        var conflicting = earlier
        conflicting.items[1].assetID = "different"
        XCTAssertNil(CopyReview(record: saved, history: [earlier, conflicting]))
        saved.pendingAssetIDs = ["d", "unknown"]
        XCTAssertNil(CopyReview(record: saved, history: [earlier]))
    }

    func testReviewRejectsCorruptAndTruncatedCopiesAcrossChunkBoundaries() throws {
        let file = directory.appendingPathComponent("clip.mov")
        let bytes = Data(repeating: 42, count: 1_048_601)
        try bytes.write(to: file)
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        try CopyReview.compare(bytes.prefix(2), with: reader)
        try CopyReview.compare(bytes.dropFirst(2), with: reader)
        XCTAssertThrowsError(try CopyReview.compare(Data([42]), with: reader))
        var different = bytes
        different[bytes.count - 1] = 43
        try reader.seek(toOffset: 0)
        XCTAssertThrowsError(try CopyReview.compare(different, with: reader))
        let names = ["clip_2.mov", "clip.mov", "clip1.mov", "clip_3.jpg", "clip_4.MOV"]
        let options = CopyReview.copies(named: "clip.mov", in: names.map { directory.appendingPathComponent($0) })
        XCTAssertEqual(options.map(\.lastPathComponent), ["clip.mov", "clip_2.mov", "clip_4.MOV"])
    }

    func testParallelReportUsesWallTimeForSpeedAndWorkTimeForStages() throws {
        var now = ContinuousClock.now
        let batch = MigrationProfiler(now: { now })
        batch.enter(nil)
        let worker = MigrationPerformance(
            retryNumber: 0, status: .finished,
            secondsByStage: ["cloud": 4, "write": 2], verifiedBytes: 40_000_000, writtenBytes: 40_000_000
        )
        batch.include(worker)
        batch.include(worker)
        now += .seconds(8)
        let report = batch.snapshot(.finished)
        let attempt = MigrationHistoryRecord.begin(target: directory, requestedCount: 2)
        let result = MigrationRunResult(
            successes: ["one", "two"].map {
                .init(assetID: $0, destinationURL: directory.appendingPathComponent($0), bytes: 40_000_000)
            },
            failures: []
        )
        let store = MigrationHistoryStore(directory: directory)
        try store.append(attempt.recording(result, performance: report))
        let saved = try XCTUnwrap(store.load().first)
        let metrics = try XCTUnwrap(saved.performance)
        XCTAssertEqual(metrics.elapsedSeconds, 8)
        XCTAssertEqual(metrics.workSeconds, 12)
        XCTAssertEqual(metrics.effectiveMBps, 10)
        XCTAssertEqual(metrics.writeMBps, 20)
        XCTAssertTrue(saved.errorReport.contains(L10n.tr("%.2f MB/s", 10.0)))
        XCTAssertTrue(metrics.stages.first?.value.contains((8.0 / 12).formatted(.percent.precision(.fractionLength(0...1)))) == true)
        XCTAssertEqual(worker.elapsedSeconds, 6)
    }

    func testStageAccountingIncludesCloudFailuresOnceAndSharesVerifiedThroughput() async throws {
        var now = ContinuousClock.now
        let profiler = MigrationProfiler(retryNumber: 2, now: { now })
        XCTAssertNil(profiler.snapshot(.checkpoint).effectiveMBps)
        do {
            try await profiler.photoRequest(.prepare) { reportDownload in
                now += .seconds(1)
                reportDownload(0.3)
                reportDownload(0.75)
                now += .seconds(2)
                throw URLError(.timedOut)
            }
            XCTFail("Expected a failed PhotoKit request")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        profiler.recordPath(temporary: true)
        await profiler.photoRequest(.temporaryExport) { progress in
            progress(0)
            now += .seconds(1)
            progress(1)
        }
        profiler.enter(.coordination)
        now += .seconds(1)
        profiler.enter(.write)
        now += .seconds(3)
        profiler.recordWrite(bytes: 80_000_000)
        profiler.recordOutcome(.init(assetID: "ok", displayName: "ok.mov", expectedBytes: 80_000_000,
                                     actualBytes: 80_000_000, destinationURL: nil, status: .verified))
        profiler.beginItem()
        profiler.enter(.write)
        now += .seconds(1)
        profiler.recordWrite(bytes: 20_000_000)
        profiler.enter(.verification)
        now += .seconds(1)
        profiler.recordOutcome(.init(assetID: "bad", displayName: "bad.mov", expectedBytes: 30_000_000,
                                     actualBytes: 20_000_000, destinationURL: nil,
                                     status: .mismatch(expected: 30_000_000, actual: 20_000_000)))
        let metrics = profiler.snapshot(.stopped)
        XCTAssertEqual(metrics.cloudRequests, 1)
        XCTAssertEqual(metrics.seconds(.cloud), 3)
        XCTAssertEqual(metrics.seconds(.prepare), 0)
        XCTAssertEqual(metrics.seconds(.temporaryExport), 1)
        XCTAssertEqual(metrics.elapsedSeconds, 10)
        XCTAssertEqual(metrics.failedItemSeconds, 2)
        XCTAssertEqual(metrics.knownSourceBytes, 110_000_000)
        XCTAssertEqual(metrics.verifiedBytes, 80_000_000)
        XCTAssertEqual(metrics.effectiveMBps, 8)
        XCTAssertEqual(metrics.writeMBps, 25)
        XCTAssertEqual(metrics.temporaryCount, 1)
        let store = MigrationHistoryStore(directory: directory)
        let result = MigrationRunResult(
            successes: [.init(assetID: "ok", destinationURL: directory, bytes: 80_000_000)],
            failures: [], sizeMismatches: [.init(assetID: "bad", destinationURL: directory,
                expectedBytes: 30_000_000, actualBytes: 20_000_000, fileWasMissing: false)]
        )
        let attempt = MigrationHistoryRecord.begin(target: directory, requestedCount: 3)
        try store.append(attempt.recording(result, performance: metrics))
        let restored = try XCTUnwrap(MigrationHistoryStore(directory: directory).load().first)
        XCTAssertEqual(restored.performance, metrics)
        XCTAssertEqual(restored.successRateText, 0.5.formatted(.percent))
        XCTAssertTrue(restored.errorReport.contains(L10n.tr("%.2f MB/s", 8.0)))
        XCTAssertTrue(restored.errorReport.contains(L10n.tr("%.2f MB/s", 25.0)))
        XCTAssertTrue(restored.errorReport.contains(L10n.tr("Copy stopped")))
        XCTAssertEqual(restored.performance?.stages.first?.label, L10n.tr("Copy file data"))
    }
}

