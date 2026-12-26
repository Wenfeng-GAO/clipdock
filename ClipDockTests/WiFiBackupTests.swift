import CryptoKit
import XCTest
@testable import ClipDock

final class WiFiBackupTests: XCTestCase {
    private let identity = SHA256.hash(data: Data(UUID().uuidString.utf8)).hex

    private func pair(host: String = "studio.local", version: Int = 1) -> WiFiPair {
        WiFiPair(version: version, host: host, port: 48237, pin: identity, token: identity, library: identity)
    }

    private func code(_ pair: WiFiPair) throws -> String {
        String(decoding: try JSONEncoder().encode(pair), as: UTF8.self)
    }

    private func part(_ index: Int = 0) -> WiFiPart {
        let video = WiFiVideo(assetID: "first", filename: "ClipDock_20260305_151515_\(identity).mov",
                              bytes: WiFiVideo.partBytes + 7)
        return WiFiPart(id: UUID(), video: video, index: index, digest: identity)
    }

    func testPairingAllowsOnlyLocalAddressesAndWiFi() throws {
        let valid = pair()
        XCTAssertEqual(try WiFiPair.parse(code(valid)), valid)
        for host in ["outside.example", "a.local/other", "http://bad.local", "a@b.local", "a.local\n", "a.local.example"] {
            XCTAssertThrowsError(try WiFiPair.parse(code(pair(host: host))))
        }
        XCTAssertThrowsError(try WiFiPair.parse(code(pair(version: 2))))
        XCTAssertThrowsError(try WiFiPair.parse("not a pairing code"))
        let request = try part(1).request(for: valid)
        XCTAssertFalse(request.allowsCellularAccess)
        XCTAssertFalse(request.allowsExpensiveNetworkAccess)
        XCTAssertFalse(request.allowsConstrainedNetworkAccess)
        XCTAssertEqual(request.url?.scheme, "https")
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.url?.lastPathComponent, "1")
        XCTAssertNil(request.url?.query)
    }

    func testOnlyMatchingReceiptCanAdvanceProgress() throws {
        let ticket = part()
        let paired = pair()
        let target = try XCTUnwrap(ticket.request(for: paired).url)
        func response(_ status: Int, _ digest: String, _ library: String, _ url: URL) -> HTTPURLResponse? {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: [
                "x-clipdock-sha256":digest, "x-clipdock-complete":"true", "x-clipdock-library":library
            ])
        }
        XCTAssertTrue(try ticket.receipt(response(204, identity, identity, target), for: paired))
        XCTAssertThrowsError(try ticket.receipt(response(200, identity, identity, target), for: paired))
        XCTAssertThrowsError(try ticket.receipt(response(507, identity, identity, target), for: paired))
        XCTAssertThrowsError(try ticket.receipt(response(204, "wrong", identity, target), for: paired))
        XCTAssertThrowsError(try ticket.receipt(response(204, identity, "other", target), for: paired))
        XCTAssertThrowsError(try ticket.receipt(response(204, identity, identity, target.appendingPathComponent("x")), for: paired))
        XCTAssertThrowsError(try ticket.receipt(nil, for: paired))
    }

    func testAutomaticRequiresPowerWiFiAndOptInWhileManualStillRequiresWiFi() {
        var ledger = WiFiLedger()
        XCTAssertFalse(ledger.mayRun(wifi: true, powered: true, usbActive: false))
        ledger.automatic = true
        XCTAssertTrue(ledger.mayRun(wifi: true, powered: true, usbActive: false))
        XCTAssertFalse(ledger.mayRun(wifi: true, powered: false, usbActive: false))
        XCTAssertFalse(ledger.mayRun(wifi: false, powered: true, usbActive: false))
        ledger.manual = true
        XCTAssertTrue(ledger.mayRun(wifi: true, powered: false, usbActive: false))
        XCTAssertFalse(ledger.mayRun(wifi: false, powered: true, usbActive: false))
        XCTAssertFalse(ledger.mayRun(wifi: true, powered: true, usbActive: true))
        ledger.paused = true
        XCTAssertFalse(ledger.mayRun(wifi: true, powered: true, usbActive: false))
    }

    func testRestartOutOfOrderAndDuplicateCallbacksCountOnce() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let storage = WiFiStorage(directory: dir)
        try storage.prepare()
        defer { try? FileManager.default.removeItem(at: dir) }
        var ledger = WiFiLedger()
        ledger.enqueue(["first","first","second"], manually: true)
        XCTAssertEqual(ledger.pending, ["first","second"])
        let a = part()
        let b = part(1)
        XCTAssertEqual(a.video.size(of: 0), 64 * 1024 * 1024)
        XCTAssertEqual(a.video.size(of: 1), 7)
        try ledger.track(a)
        XCTAssertEqual(ledger.nextPart()?.index, 1)
        try ledger.track(b)
        XCTAssertEqual(ledger.nextPart()?.assetID, "second")
        try ledger.acknowledge(b.id.uuidString, published: true)
        XCTAssertTrue(ledger.verified.isEmpty)
        try storage.save(ledger)
        var reopened = try storage.load()
        XCTAssertEqual(reopened.queuedBytes, WiFiVideo.partBytes)
        try reopened.acknowledge(a.id.uuidString, published: false)
        try reopened.acknowledge(a.id.uuidString, published: false)
        try storage.save(reopened)
        var restored = try storage.load()
        restored.enqueue(["first","second","third"], manually: false)
        XCTAssertEqual(restored.pending, ["second","third"])
        XCTAssertEqual(restored.verified, ["first":WiFiVideo.partBytes+7])
        XCTAssertNotNil(restored.lastBackup)
        XCTAssertTrue(restored.partial.isEmpty)
        XCTAssertTrue(restored.tickets.isEmpty)
        XCTAssertNil(restored.nextPart(excluding: ["second","third"]))
    }

    func testMissingPublicationRequiresRetryAndPruneOnlyTouchesOwnedFiles() throws {
        var ledger = WiFiLedger()
        ledger.enqueue(["first"], manually: true)
        let a = part()
        let b = part(1)
        try ledger.track(a)
        try ledger.acknowledge(a.id.uuidString, published: false)
        try ledger.track(b)
        XCTAssertThrowsError(try ledger.acknowledge(b.id.uuidString, published: false))
        XCTAssertEqual(ledger.nextPart()?.index, 0)
        XCTAssertTrue(ledger.verified.isEmpty)
        for index in 0..<35 { ledger.recordFailure("failure \(index)") }
        XCTAssertEqual(ledger.issues.count, 30)
        XCTAssertEqual(ledger.issues.first?.message, "failure 34")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let storage = WiFiStorage(directory: dir)
        try storage.prepare()
        defer { try? FileManager.default.removeItem(at: dir) }
        let keep = storage.partURL(a.id)
        let orphan = storage.partURL(b.id)
        let external = storage.cache.appendingPathComponent("other.mov")
        for url in [keep, orphan, external] { try Data([42]).write(to: url) }
        try storage.prune(keeping: [a.id.uuidString])
        XCTAssertTrue(FileManager.default.fileExists(atPath: keep.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: external.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
    }
}
