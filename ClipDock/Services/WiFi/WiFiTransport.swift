import Foundation

struct ReceiverStatus: Decodable, Sendable {
    let version: Int
    let library: String
    let folder: String
    let available: Int64
}

/// Both the foreground handshake and the system upload daemon authenticate
/// exactly the certificate scanned on the Mac. No global trust exception.
final class WiFiTransport: NSObject, URLSessionTaskDelegate, Sendable {
    static let prefix = "com.wenfeng.clipdock.upload."
    let pair: WiFiPair

    init(pair: WiFiPair) {
        self.pair = pair
    }

    private func configure(_ config: URLSessionConfiguration) {
        config.allowsCellularAccess = false
        config.allowsExpensiveNetworkAccess = false
        config.allowsConstrainedNetworkAccess = false
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = 2
    }

    func probe() async throws -> ReceiverStatus {
        let config = URLSessionConfiguration.ephemeral
        configure(config)
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 25
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: pair.request(path: "status"))
        guard let http = response as? HTTPURLResponse else { throw WiFiFailure.pairing }
        guard http.statusCode == 200 else { throw WiFiFailure.server(http.statusCode) }
        let status = try JSONDecoder().decode(ReceiverStatus.self, from: data)
        guard status.version == 1, status.library == pair.library else { throw WiFiFailure.pairing }
        return status
    }

    func backgroundSession(id: String) -> URLSession {
        let config = URLSessionConfiguration.background(withIdentifier: id)
        configure(config)
        config.sessionSendsLaunchEvents = true
        config.timeoutIntervalForRequest = 180
        config.timeoutIntervalForResource = 8 * 3600
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func urlSession(
        _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust, pair.accepts(trust, host: space.host) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let key = task.taskDescription, let id = session.configuration.identifier else { return }
        let response = task.response as? HTTPURLResponse
        DispatchQueue.main.async {
            WiFiBackup.shared.finished(key: key, sessionID: id, response: response, error: error)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard let id = session.configuration.identifier else { return }
        DispatchQueue.main.async {
            WiFiBackup.shared.finishedEvents(for: id)
        }
    }
}
