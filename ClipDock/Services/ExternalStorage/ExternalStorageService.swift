import Foundation

enum ExternalStorageError: LocalizedError {
    case missingBookmark
    case invalidBookmark
    case folderNotWritable

    var errorDescription: String? {
        switch self {
        case .missingBookmark:
            return L10n.tr("No external folder selected yet.")
        case .invalidBookmark:
            return L10n.tr("Saved external folder permission expired. Please select the folder again.")
        case .folderNotWritable:
            return L10n.tr("Selected external folder is not writable.")
        }
    }
}

protocol ExternalStorageServicing: Sendable {
    func saveFolderBookmark(_ folderURL: URL) throws
    func resolveSavedFolderURL() throws -> URL?
    func validateFolderWritable(_ folderURL: URL) -> Bool
}

// Immutable configuration. UserDefaults is thread-safe, and the view model serializes bookmark updates.
final class ExternalStorageService: ExternalStorageServicing, @unchecked Sendable {
    private let bookmarkKey = "clipdock.external.folder.bookmark"
    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    func saveFolderBookmark(_ folderURL: URL) throws {
        // Security-scoped bookmark options are macOS-only. On iOS, persist a minimal bookmark
        // and rely on the security-scoped URL behavior from UIDocumentPicker.
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkCreationOptions = [.minimalBookmark]
        #endif

        let bookmarkData = try folderURL.bookmarkData(
            options: options,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        userDefaults.set(bookmarkData, forKey: bookmarkKey)
    }

    func resolveSavedFolderURL() throws -> URL? {
        guard let bookmarkData = userDefaults.data(forKey: bookmarkKey) else {
            return nil
        }

        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkResolutionOptions = []
        #endif

        var isStale = false
        let folderURL = try URL(
            resolvingBookmarkData: bookmarkData,
            options: options,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )

        if isStale {
            try saveFolderBookmark(folderURL)
        }

        return folderURL
    }

    func validateFolderWritable(_ folderURL: URL) -> Bool {
        do {
            return try withSecurityScopedAccess(to: folderURL) {
                try Self.probeWritableFolder(folderURL)
                return true
            }
        } catch {
            return false
        }
    }

    /// Caller holds the selected folder's security scope. Never recreate a missing mount.
    static func probeWritableFolder(_ folderURL: URL) throws {
        let probe = folderURL.appendingPathComponent(".clipdock_write_probe_\(UUID().uuidString)")
        try Data("probe".utf8).write(to: probe, options: .atomic)
        try FileManager.default.removeItem(at: probe)
    }

    private func withSecurityScopedAccess<T>(to folderURL: URL, _ action: () throws -> T) throws -> T {
        let started = folderURL.startAccessingSecurityScopedResource()
        if !started {
            throw ExternalStorageError.invalidBookmark
        }
        defer {
            if started {
                folderURL.stopAccessingSecurityScopedResource()
            }
        }
        return try action()
    }
}
