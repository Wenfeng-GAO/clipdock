import CryptoKit
import Foundation
import Security

struct WiFiPair: Codable, Equatable, Sendable {
    let version: Int
    let host: String
    let port: Int
    let pin: String
    let token: String
    let library: String

    static func parse(_ code: String) throws -> Self {
        guard code.utf8.count < 2048,
              let value = try? JSONDecoder().decode(Self.self, from: Data(code.utf8)),
              value.version == 1, (1...65535).contains(value.port),
              validHost(value.host), [value.pin, value.token, value.library].allSatisfy(isDigest)
        else { throw WiFiFailure.pairing }
        return value
    }

    private static func validHost(_ host: String) -> Bool {
        #if targetEnvironment(simulator)
        if host == "127.0.0.1" { return true }
        #endif
        return host.range(of: #"^[A-Za-z0-9][A-Za-z0-9-]{0,62}\.local\z"#, options: .regularExpression) != nil
    }

    static func isDigest(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    func request(path: String) throws -> URLRequest {
        guard Self.validHost(host), let url = URL(string: "https://\(host):\(port)/v1/" + path),
              url.host?.lowercased() == host.lowercased(), url.port == port else { throw WiFiFailure.pairing }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.allowsCellularAccess = false
        request.allowsExpensiveNetworkAccess = false
        request.allowsConstrainedNetworkAccess = false
        return request
    }

    func accepts(_ trust: SecTrust, host challengedHost: String) -> Bool {
        guard host.caseInsensitiveCompare(challengedHost) == .orderedSame,
              let certs = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = certs.first, SHA256.hash(data: SecCertificateCopyData(leaf) as Data).hex == pin,
              SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString)) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [leaf] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else { return false }
        return SecTrustEvaluateWithError(trust, nil)
    }
}

extension SHA256.Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

enum WiFiKeychain {
    private static let key: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.wenfeng.clipdock.wifi",
        kSecAttrAccount as String: "receiver"
    ]

    static func load() throws -> WiFiPair? {
        var query = key
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw WiFiFailure.storage }
        return try WiFiPair.parse(String(decoding: data, as: UTF8.self))
    }

    static func save(_ pair: WiFiPair) throws {
        let update: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(pair),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(key as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            let item = key.merging(update) { _, value in value }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw WiFiFailure.storage }
        } else if status != errSecSuccess {
            throw WiFiFailure.storage
        }
    }

    static func remove() throws {
        let status = SecItemDelete(key as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw WiFiFailure.storage }
    }
}

enum WiFiFailure: LocalizedError {
    case pairing, storage, invalidReceipt, phoneFull, missing, unavailable, unsupported, permission, differentFolder
    case server(Int)

    var errorDescription: String? {
        switch self {
        case .pairing: L10n.tr("Scan a valid pairing code from ClipDock Receiver.")
        case .differentFolder: L10n.tr("This is a different backup folder. Unpair the previous destination first.")
        case .storage: L10n.tr("Could not save Wi-Fi backup settings or progress.")
        case .invalidReceipt: L10n.tr("The Mac did not confirm this copy. Retry to verify it.")
        case .phoneFull: L10n.tr("Free some iPhone space to prepare the next video.")
        case .missing: L10n.tr("The video is no longer available in Photos.")
        case .unavailable: L10n.tr("Original unavailable locally. Download it in Photos or allow iCloud.")
        case .unsupported: L10n.tr("This video format is not supported for Wi-Fi backup.")
        case .permission: L10n.tr("Photo access is required before migrating videos.")
        case .server(401): L10n.tr("The Mac rejected this pairing. Pair again.")
        case .server(409): L10n.tr("A different file already exists. Check the folder on your Mac.")
        case .server(422): L10n.tr("The Mac could not verify the video. Retry the backup.")
        case .server(507): L10n.tr("The destination is out of space. Choose a folder with enough space.")
        case .server(503): L10n.tr("Reconnect the drive to your Mac and restart the receiver.")
        case .server(let status): L10n.tr("Mac receiver error (HTTP %d).", status)
        }
    }

    static func message(_ error: Error) -> String {
        let cause = error as NSError
        if cause.domain == NSURLErrorDomain {
            let reason = [NSURLErrorServerCertificateUntrusted, NSURLErrorSecureConnectionFailed, NSURLErrorCancelled].contains(cause.code)
                ? L10n.tr("Check the Mac identity and pair again.")
                : L10n.tr("Check Wi-Fi, Local Network access and the Mac receiver.")
            return "\(reason) (\(cause.code))"
        }
        if error is WiFiFailure { return error.localizedDescription }
        return "\(error.localizedDescription) · \(cause.domain) (\(cause.code))"
    }
}
