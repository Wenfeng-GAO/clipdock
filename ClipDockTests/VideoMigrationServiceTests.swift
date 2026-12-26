import AVFoundation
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
