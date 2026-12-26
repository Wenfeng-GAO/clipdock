import Foundation

struct WiFiVideo: Codable, Equatable, Sendable {
    static let partBytes: Int64 = 64 * 1024 * 1024
    let assetID: String
    let filename: String
    let bytes: Int64

    var partCount: Int { Int((bytes - 1) / Self.partBytes) + 1 }

    func size(of index: Int) -> Int64 {
        min(Self.partBytes, bytes - Int64(index) * Self.partBytes)
    }
}

struct WiFiPart: Codable, Equatable, Sendable {
    let id: UUID
    let video: WiFiVideo
    let index: Int
    let digest: String

    func request(for pair: WiFiPair) throws -> URLRequest {
        var request = try pair.request(path: "videos/\(video.filename)/\(index)")
        request.httpMethod = "PUT"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(String(video.bytes), forHTTPHeaderField: "X-ClipDock-Bytes")
        request.setValue(digest, forHTTPHeaderField: "X-ClipDock-SHA256")
        return request
    }

    func receipt(_ response: HTTPURLResponse?, for pair: WiFiPair) throws -> Bool {
        guard let response else { throw WiFiFailure.invalidReceipt }
        guard response.statusCode == 204 else { throw WiFiFailure.server(response.statusCode) }
        guard response.url == (try request(for: pair)).url,
              response.value(forHTTPHeaderField: "X-ClipDock-Library") == pair.library,
              response.value(forHTTPHeaderField: "X-ClipDock-SHA256") == digest,
              let text = response.value(forHTTPHeaderField: "X-ClipDock-Complete"),
              let complete = Bool(text) else { throw WiFiFailure.invalidReceipt }
        return complete
    }
}

struct WiFiProgress: Codable, Sendable {
    let video: WiFiVideo
    var acknowledged: Set<Int> = []
    var published = false
}

struct WiFiIssue: Codable, Identifiable {
    var id = UUID()
    var date = Date()
    let message: String
}

struct WiFiBatch: Codable {
    var started = Date()
    var count: Int
    var completed = 0
    var bytes: Int64 = 0
    var updated = Date()

    var rate: Double {
        let seconds = updated.timeIntervalSince(started)
        return seconds > 0 ? Double(bytes) / seconds / 1_000_000 : 0
    }
}

/// Separate from USB migration records and deletion eligibility. A server
/// receipt counts once, even if callbacks are replayed or arrive out of order.
struct WiFiLedger: Codable {
    var library = ""
    var sessionID = WiFiTransport.prefix + UUID().uuidString
    var folder = ""
    var since = Date()
    var automatic = false
    var includeExisting = false
    var allowCloud = false
    var paused = false
    var manual = false
    var pending: [String] = []
    var partial: [String: WiFiProgress] = [:]
    var tickets: [String: WiFiPart] = [:]
    var verified: [String: Int64] = [:]
    var issues: [WiFiIssue] = []
    var batch: WiFiBatch?
    var lastBackup: Date?
    var lastScan: Date?
    var lastError: String?
    var retryAfter: Date?

    var verifiedBytes: Int64 { verified.values.reduce(0, +) }

    var queuedBytes: Int64 {
        tickets.values.reduce(0) { $0 + $1.video.size(of: $1.index) }
    }

    func mayRun(wifi: Bool, powered: Bool, usbActive: Bool) -> Bool {
        wifi && !paused && !usbActive && (manual || (automatic && powered))
    }

    mutating func enqueue(_ ids: [String], manually: Bool) {
        let starting = pending.isEmpty
        var seen = Set(pending)
        for id in ids where verified[id] == nil && seen.insert(id).inserted {
            pending.append(id)
        }
        manual = manually && !pending.isEmpty
        if !pending.isEmpty {
            if starting { batch = WiFiBatch(count: pending.count) }
            else if let completed = batch?.completed { batch?.count = completed + pending.count }
        }
        lastError = nil
        lastScan = Date()
    }

    func nextPart(excluding skipped: Set<String> = []) -> (assetID: String, index: Int)? {
        for id in pending where !skipped.contains(id) {
            guard let file = partial[id] else { return (id, 0) }
            let sending = Set(tickets.values.filter { $0.video.assetID == id }.map(\.index))
            for index in 0..<file.video.partCount where !file.acknowledged.contains(index) && !sending.contains(index) {
                return (id, index)
            }
        }
        return nil
    }

    mutating func track(_ part: WiFiPart) throws {
        let id = part.video.assetID
        guard pending.contains(id), (0..<part.video.partCount).contains(part.index) else {
            throw WiFiFailure.invalidReceipt
        }
        if let existing = partial[id], existing.video != part.video {
            throw WiFiFailure.invalidReceipt
        }
        if partial[id] == nil { partial[id] = WiFiProgress(video: part.video) }
        tickets[part.id.uuidString] = part
    }

    mutating func acknowledge(_ key: String, published: Bool) throws {
        guard let part = tickets.removeValue(forKey: key) else { return }
        let id = part.video.assetID
        guard var file = partial[id], file.video == part.video else { throw WiFiFailure.invalidReceipt }
        file.acknowledged.insert(part.index)
        file.published = file.published || published
        if file.acknowledged.count == file.video.partCount {
            partial.removeValue(forKey: id)
            // A missing receiver manifest must force a full retry instead of
            // inferring completion from a collection of independent HTTP 204s.
            guard file.published else { throw WiFiFailure.invalidReceipt }
            verified[id] = file.video.bytes
            pending.removeAll { $0 == id }
            batch?.completed += 1
            batch?.bytes += file.video.bytes
            batch?.updated = Date()
            lastBackup = Date()
            if pending.isEmpty { manual = false }
        } else {
            partial[id] = file
        }
    }

    mutating func recordFailure(_ message: String) {
        lastError = message
        issues.insert(WiFiIssue(message: message), at: 0)
        if issues.count > 30 { issues.removeLast() }
    }
}

struct WiFiStorage: Sendable {
    var directory = URL.applicationSupportDirectory.appendingPathComponent("WiFiBackup", isDirectory: true)

    var cache: URL { directory.appendingPathComponent("Outgoing", isDirectory: true) }
    private var stateURL: URL { directory.appendingPathComponent("queue.json") }

    func prepare() throws {
        var root = directory
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
    }

    func partURL(_ id: UUID) -> URL {
        cache.appendingPathComponent(id.uuidString).appendingPathExtension("part")
    }

    func load() throws -> WiFiLedger {
        do {
            return try JSONDecoder().decode(WiFiLedger.self, from: Data(contentsOf: stateURL))
        } catch CocoaError.fileReadNoSuchFile {
            return WiFiLedger()
        }
    }

    func save(_ ledger: WiFiLedger) throws {
        let data = try JSONEncoder().encode(ledger)
        try data.write(to: stateURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func prune(keeping live: Set<String>) throws {
        let files = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
        for file in files {
            let name = file.deletingPathExtension().lastPathComponent
            guard UUID(uuidString: name) != nil, ["part", "source"].contains(file.pathExtension),
                  !live.contains(name) else { continue }
            try FileManager.default.removeItem(at: file)
        }
    }
}
