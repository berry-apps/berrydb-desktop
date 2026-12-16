import Foundation
import Security

/// The URLSession an HTTP driver sends its requests through.
///
/// URLSession's default trust evaluation checks the URL's host against the
/// system roots. That is wrong in two cases, and for those the session gets
/// a delegate that evaluates `ServerTrust` instead: through an SSH tunnel
/// the URL's host is the tunnel's local address while the certificate
/// names the profile's host, and a verifying profile with a CA file trusts
/// that CA only. Otherwise the session is the plain ephemeral one the
/// drivers always used.
///
/// A session made here is invalidated when the last reference goes away,
/// because URLSession holds its delegate until invalidated. It is not
/// invalidated earlier, on close: creating a task in an invalidated session
/// raises an Objective-C exception ("Task created in a session that has been
/// invalidated") that Swift cannot catch, observed on macOS 27.2 with
/// `data(for:)` after `finishTasksAndInvalidate()`, and an introspector or a
/// request already past a connection's closed check still holds the session.
public final class HTTPDriverSession: Sendable {
    let urlSession: URLSession
    private let owned: Bool

    /// A session for requests to `endpoint`, the base URL the driver built
    /// from `config`. Throws when the profile's CA file is unusable.
    public init(config: ConnectionConfig, endpoint: URL) throws {
        if let host = endpoint.host,
           let trust = try ServerTrust.custom(for: config, dialedHost: host)
        {
            let port = endpoint.port ?? (endpoint.scheme == "http" ? 80 : 443)
            let delegate = ServerTrustDelegate(trust: trust, host: host, port: port)
            urlSession = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        } else {
            urlSession = URLSession(configuration: .ephemeral)
        }
        owned = true
    }

    /// Sends through `session`, which stays the caller's to invalidate. Tests
    /// pass a session with a stub URLProtocol here.
    public init(session: URLSession) {
        urlSession = session
        owned = false
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await urlSession.data(for: request)
    }

    deinit {
        if owned { urlSession.finishTasksAndInvalidate() }
    }
}

/// Evaluates `trust` on server-trust challenges from the driver's endpoint
/// and leaves every other challenge, such as one from a redirect target, to
/// the default handling.
///
/// Hosts are compared in lower case: URLSession reports a challenge for
/// `https://LOCALHOST/` with the host `localhost` (observed on macOS 27.2),
/// and an exact match would hand a profile host with an upper-case letter
/// to the default handling, which trusts the system roots instead of the
/// CA file.
final class ServerTrustDelegate: NSObject, URLSessionDelegate, Sendable {
    let trust: ServerTrust
    /// The endpoint's host, lower case.
    let host: String
    let port: Int

    init(trust: ServerTrust, host: String, port: Int) {
        self.trust = trust
        self.host = host.lowercased()
        self.port = port
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              space.host.lowercased() == host, space.port == port,
              let serverTrust = space.serverTrust
        else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        if trust.evaluate(serverTrust) {
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
