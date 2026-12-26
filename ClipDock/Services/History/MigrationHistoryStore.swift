import Foundation

protocol MigrationHistoryStoring {
    func load() throws -> [MigrationHistoryRecord]
    func append(_ record: MigrationHistoryRecord) throws
    func clear() throws
}

final class MigrationHistoryStore: MigrationHistoryStoring {
    private static let writes = DispatchQueue(label: "com.wenfeng.clipdock.migration-history")
    private let fileURL: URL
    private let maxRecords: Int

    init(maxRecords: Int = 20, directory: URL = .documentsDirectory) {
        self.maxRecords = maxRecords
        self.fileURL = directory.appendingPathComponent("migration_history.json")
    }

    func load() throws -> [MigrationHistoryRecord] {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([MigrationHistoryRecord].self, from: data)
    }

    func append(_ record: MigrationHistoryRecord) throws {
        try Self.writes.sync {
            var records = try load()
            // Each checkpoint replaces only the earlier snapshot of this attempt.
            records.removeAll { $0.id == record.id }
            records.insert(record, at: 0)

            // Successful runs must not evict the last 20 troubleshooting records.
            var errors = 0
            var other = 0
            let retained = records.filter { entry in
                if entry.failures > 0 {
                    errors += 1
                    return errors <= maxRecords
                }
                other += 1
                return other <= maxRecords
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(retained)
            try data.write(to: fileURL, options: [.atomic])
        }
    }

    func clear() throws {
        try Self.writes.sync {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
        }
    }
}
