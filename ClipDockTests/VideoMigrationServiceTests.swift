import AVFoundation
import os
import XCTest
@testable import ClipDock

final class VideoMigrationServiceTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let service = VideoMigrationService()

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    func testCopyPublishesOnlyVerifiedVideoAndProtectsAnExistingName() async throws {
        let source = try await makeVideo()
        let bytes = try Data(contentsOf: source)
        let destination = folder.appendingPathComponent("copy.mov")
        let profiler = MigrationProfiler()
        let result = try await service.copyOriginal(at: source, to: destination, expectedBytes: Int64(bytes.count), profiler: profiler)
        let metrics = profiler.snapshot(.finished)
        XCTAssertEqual(metrics.writtenBytes, Int64(bytes.count))
        XCTAssertGreaterThan(metrics.seconds(.prepare), 0)
        XCTAssertGreaterThan(metrics.seconds(.write), 0)
        XCTAssertGreaterThan(metrics.seconds(.verification), 0)
        XCTAssertGreaterThan(metrics.seconds(.coordination), 0)
        XCTAssertEqual(result, .match(bytes: Int64(bytes.count)))
        XCTAssertEqual(try Data(contentsOf: destination), bytes)

        let existing = Data("existing file".utf8)
        try existing.write(to: destination)
        do {
            _ = try await service.copyOriginal(at: source, to: destination, expectedBytes: Int64(bytes.count))
            XCTFail("Publishing to a name already taken should fail")
        } catch VideoMigrationError.copyFailed(let reason) {
            XCTAssertTrue(reason.contains(NSCocoaErrorDomain))
        }
        XCTAssertEqual(try Data(contentsOf: destination), existing)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["copy.mov", "source.mov"])
    }

    func testSizeMismatchCleansStagingAndCanBeRetried() async throws {
        let source = try await makeVideo()
        let size = Int64(try Data(contentsOf: source).count)
        let destination = folder.appendingPathComponent("copy.mov")
        let result = try await service.copyOriginal(at: source, to: destination, expectedBytes: size + 1)
        XCTAssertEqual(result, .mismatch(expected: size + 1, actual: size))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["source.mov"])
        let retry = try await service.copyOriginal(at: source, to: destination, expectedBytes: size)
        XCTAssertEqual(retry, .match(bytes: size))
    }

    func testUnreadableOriginalReportsSourceStageAndCode() async throws {
        let source = folder.appendingPathComponent("broken.mov")
        try Data(count: 64).write(to: source)
        let destination = folder.appendingPathComponent("copy.mov")
        do {
            _ = try await service.copyOriginal(at: source, to: destination, expectedBytes: 64)
            XCTFail("Invalid video should fail before publication")
        } catch VideoMigrationError.exportFailed(let reason) {
            XCTAssertTrue(reason.contains("Domain ("))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testMissingDestinationIsDetectedWithAnIntactOriginal() async throws {
        let source = try await makeVideo()
        let original = try Data(contentsOf: source)
        let drive = folder.appendingPathComponent("Disconnected", isDirectory: true)
        let destination = drive.appendingPathComponent("copy.mov")
        var health = DestinationHealth()
        do {
            _ = try await service.copyOriginal(at: source, to: destination, expectedBytes: Int64(original.count))
            XCTFail("A missing folder must not accept the copy")
        } catch let error as VideoMigrationError {
            XCTAssertEqual(error.stage, "driveWrite")
            XCTAssertNotNil(health.check(after: error, mismatch: false, at: drive))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: drive.path))
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertNotNil(health.check(after: .verificationFailed("unreadable"), mismatch: false, at: drive))
        XCTAssertNotNil(health.check(after: nil, mismatch: true, at: drive))
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: false)
        XCTAssertNil(health.check(after: .verificationFailed("bad video"), mismatch: false, at: drive))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: drive.path), [])
        let retry = try await service.copyOriginal(at: source, to: destination, expectedBytes: Int64(original.count))
        XCTAssertEqual(retry, .match(bytes: Int64(original.count)))
    }

    func testFullDriveStopsOnFirstErrorEvenWhenSmallProbesSucceed() throws {
        let noSpace = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        let cocoa = NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteOutOfSpace.rawValue)
        let wrapped = NSError(
            domain: NSCocoaErrorDomain, code: CocoaError.fileWriteUnknown.rawValue,
            userInfo: [NSUnderlyingErrorKey: noSpace]
        )
        for cause in [noSpace, cocoa, wrapped] {
            var health = DestinationHealth()
            let error = VideoMigrationError.writeError(cause)
            XCTAssertEqual(error.stage, "driveWrite")
            XCTAssertTrue(error.localizedDescription.contains(cause.domain))
            let issue = health.check(after: error, mismatch: false, at: folder)
            XCTAssertEqual(issue, L10n.tr("The destination is out of space. Choose a folder with enough space."))
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    func testOnlyConsecutiveWriteFailuresStopAWritableDrive() throws {
        var health = DestinationHealth()
        let error = VideoMigrationError.copyFailed("NSCocoaErrorDomain (4)")
        XCTAssertNil(health.check(after: error, mismatch: false, at: folder))
        XCTAssertNil(health.check(after: error, mismatch: false, at: folder))
        XCTAssertNil(health.check(after: nil, mismatch: false, at: folder))
        XCTAssertNil(health.check(after: error, mismatch: false, at: folder))
        XCTAssertNil(health.check(after: error, mismatch: false, at: folder))
        XCTAssertNotNil(health.check(after: error, mismatch: false, at: folder))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testNextWriteCanFinishWhileFirstCopyAwaitsVerification() async throws {
        let source = try await makeVideo()
        let original = try Data(contentsOf: source)
        let first = folder.appendingPathComponent("first.mov")
        let second = folder.appendingPathComponent("second.mov")
        let count = OSAllocatedUnfairLock(initialState: 0)
        let drive = VideoCopyDestination { staging in
            let check = count.withLock {
                $0 += 1
                return $0
            }
            if check == 1 {
                await TestWait.until { FileManager.default.fileExists(atPath: second.path) }
                XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
            }
            return try await VideoMigrationService.videoDuration(at: staging)
        }
        let size = Int64(original.count)
        async let checking = drive.copyOriginal(at: source, to: first, expectedBytes: size)
        await TestWait.until { count.withLock { $0 == 1 } }
        let next = try await drive.copyOriginal(at: source, to: second, expectedBytes: size)
        let previous = try await checking
        XCTAssertEqual(previous, .match(bytes: size))
        XCTAssertEqual(next, .match(bytes: size))
        XCTAssertEqual(try Data(contentsOf: first), original)
        XCTAssertEqual(try Data(contentsOf: second), original)
    }

    func testBoundedPipelinePublishesOutOfOrderWithoutOverwritingNames() async throws {
        let source = try await makeVideo()
        let bytes = try Data(contentsOf: source)
        let ids = ["slow", "fast", "third", "fourth", "fifth", "sixth"]
        let existing = folder.appendingPathComponent("same.mov")
        let sentinel = Data("keep".utf8)
        try sentinel.write(to: existing)
        let profiler = MigrationProfiler()
        let activity = OSAllocatedUnfairLock(initialState: (active: 0, peak: 0, completed: [Int]()))
        let result = await service.runPipeline(
            ids, to: folder, attempt: .begin(target: folder, requestedCount: ids.count),
            profiler: profiler, progress: { event in
                if !event.isIndeterminate { activity.withLock { $0.completed.append(event.completed) } }
            }, capacityReader: LargeVolume()
        ) { id in
            MigrationInput(
                assetID: id, displayName: id, outputName: "same.mov", expectedBytes: Int64(bytes.count)
            ) { destination, drive, worker in
                activity.withLock {
                    $0.active += 1
                    $0.peak = max($0.peak, $0.active)
                }
                defer { activity.withLock { $0.active -= 1 } }
                try await worker.photoRequest(.prepare) { progress in
                    progress(0.5)
                    if id == "slow" {
                        await TestWait.until { activity.withLock { !$0.completed.isEmpty } }
                    } else {
                        await TestWait.until { activity.withLock { $0.peak == 3 } }
                        try Task.checkCancellation()
                    }
                }
                worker.recordPath(temporary: false)
                return try await drive.copyOriginal(
                    at: source, to: destination, expectedBytes: Int64(bytes.count), profiler: worker
                )
            }
        }
        let report = profiler.snapshot(.finished)
        XCTAssertEqual(activity.withLock { $0.peak }, 3)
        XCTAssertEqual(activity.withLock { $0.completed }, Array(1...ids.count))
        XCTAssertNotEqual(result.successes.first?.assetID, "slow")
        XCTAssertEqual(Set(result.successes.map(\.assetID)), Set(ids))
        XCTAssertEqual(result.failures, [])
        XCTAssertEqual(result.pendingAssetIDs, [])
        XCTAssertEqual(Set(result.successes.map(\.destinationURL)).count, ids.count)
        XCTAssertEqual(try Data(contentsOf: existing), sentinel)
        for success in result.successes {
            XCTAssertEqual(try Data(contentsOf: success.destinationURL), bytes)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, ids.count + 2)
        XCTAssertEqual(report.verifiedBytes, Int64(bytes.count * ids.count))
        XCTAssertEqual(report.writtenBytes, report.verifiedBytes)
        XCTAssertEqual(report.cloudRequests, ids.count)
        XCTAssertEqual(report.directCount, ids.count)
        XCTAssertEqual(report.knownSourceCount, ids.count)
    }

    func testLossCancelsPrefetchAndPreservesEveryUnpublishedID() async throws {
        let source = try await makeVideo()
        let original = try Data(contentsOf: source)
        let driveFolder = folder.appendingPathComponent("lost", isDirectory: true)
        let ids = ["bad", "prefetch1", "prefetch2", "queued", "last"]
        let storage = MigrationHistoryStore(directory: folder)
        let batch = VideoMigrationService(historyStore: storage)
        let started = OSAllocatedUnfairLock(initialState: Set<String>())
        let result = await batch.runPipeline(
            ids, to: driveFolder, attempt: .begin(target: driveFolder, requestedCount: ids.count),
            profiler: MigrationProfiler(), progress: { _ in }, capacityReader: LargeVolume()
        ) { id in
            MigrationInput(
                assetID: id, displayName: id, outputName: "video.mov", expectedBytes: Int64(original.count)
            ) { destination, drive, worker in
                started.withLock { _ = $0.insert(id) }
                if id == "bad" {
                    await TestWait.until { started.withLock { $0.count == 3 } }
                } else {
                    try await Task.sleep(for: .seconds(3))
                    XCTFail("Pending work should be cancelled when the folder disappears")
                }
                return try await drive.copyOriginal(
                    at: source, to: destination, expectedBytes: Int64(original.count), profiler: worker
                )
            }
        }
        XCTAssertNotNil(result.destinationIssue)
        XCTAssertEqual(result.failures.map(\.assetID), ["bad"])
        XCTAssertEqual(result.failures.first?.stage, "driveWrite")
        XCTAssertEqual(result.pendingAssetIDs, Array(ids.dropFirst()))
        XCTAssertEqual(started.withLock { $0 }, Set(ids.prefix(3)))
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: driveFolder.path))
        let saved = try XCTUnwrap(storage.load().first)
        XCTAssertEqual(saved.unfinishedAssetIDs, Set(ids))
        XCTAssertEqual(saved.destinationIssue, result.destinationIssue)
    }

    func testCancelDrainsWorkersAndLeavesOnlyPendingVideos() async throws {
        let ids = ["one", "two", "three", "four"]
        let started = OSAllocatedUnfairLock(initialState: 0)
        let task = Task { [folder, service] in
            await service.runPipeline(
                ids, to: folder, attempt: .begin(target: folder, requestedCount: ids.count),
                profiler: MigrationProfiler(), progress: { _ in }, capacityReader: LargeVolume()
            ) { id in
                MigrationInput(assetID: id, displayName: id, outputName: "video.mov", expectedBytes: 10) { _, _, _ in
                    started.withLock { $0 += 1 }
                    defer { started.withLock { $0 -= 1 } }
                    try await Task.sleep(for: .seconds(5))
                    XCTFail("All outstanding tasks should receive cancellation")
                    return .match(bytes: 10)
                }
            }
        }
        await TestWait.until { started.withLock { $0 == 3 } }
        XCTAssertEqual(started.withLock { $0 }, 3)
        task.cancel()
        let result = await task.value
        XCTAssertEqual(started.withLock { $0 }, 0)
        XCTAssertEqual(result.totalCount, 0)
        XCTAssertEqual(result.pendingAssetIDs, ids)
        XCTAssertNil(result.destinationIssue)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    func testSmallSpaceLargeAndUnknownSizesUseOneSlot() {
        let first = folder.appendingPathComponent("first")
        var window = MigrationWindow()
        XCTAssertTrue(window.accepts(bytes: Int64.max, available: nil))
        window.reserve(first, bytes: 500_000_000)
        XCTAssertFalse(window.accepts(bytes: 1, available: nil))
        XCTAssertFalse(window.accepts(bytes: 1, available: 900_000_000))
        XCTAssertFalse(window.accepts(bytes: 0, available: 8_000_000_000))
        XCTAssertFalse(window.accepts(bytes: Int64.max, available: 8_000_000_000))
        XCTAssertFalse(window.accepts(bytes: 500_000_001, available: 3_000_000_000))
        XCTAssertTrue(window.accepts(bytes: 500_000_000, available: 3_000_000_000))
        window.release(first)
        window.reserve(first, bytes: 0)
        XCTAssertFalse(window.accepts(bytes: 1, available: 4_000_000_000))
    }

    private struct LargeVolume: VolumeCapacityReading {
        func snapshot(at url: URL) -> VolumeCapacitySnapshot {
            VolumeCapacitySnapshot(availableBytes: 8_000_000_000)
        }
    }

    private func makeVideo() async throws -> URL {
        let source = folder.appendingPathComponent("source.mov")
        let writer = try AVAssetWriter(outputURL: source, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
        let frame = try XCTUnwrap(buffer)
        guard adaptor.append(frame, withPresentationTime: .zero) else {
            throw writer.error ?? CocoaError(.fileWriteUnknown)
        }
        writer.endSession(atSourceTime: CMTime(seconds: 4, preferredTimescale: 600))
        input.markAsFinished()
        await writer.finishWriting()
        if let error = writer.error { throw error }
        return source
    }
}
