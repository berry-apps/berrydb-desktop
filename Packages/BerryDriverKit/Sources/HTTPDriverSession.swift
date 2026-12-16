import Foundation
import Security

/// The URLSession an HTTP driver sends its requests through.
///
/// Through an SSH tunnel the request URL's host is the tunnel's local
/// address, so URLSession's default trust evaluation would check the
/// certificate against 127.0.0.1 and reject every server whose certificate
/// does not list that address. For a tunneled TLS config the session gets a
/// delegate that evaluates the same system trust for the profile's host
/// instead. Otherwise the session is the plain ephemeral one the drivers
/// always used.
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

    public init(config: ConnectionConfig) {
        if let delegate = TunnelServerTrustDelegate(config: config) {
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

/// Evaluates server trust for the profile's host on challenges from the
/// tunnel's local endpoint, and leaves every other challenge, such as one
/// from a redirect target, to the default handling.
final class TunnelServerTrustDelegate: NSObject, URLSessionDelegate, Sendable {
    let serverName: String
    let tunnelHost: String
    let tunnelPort: Int

    init?(config: ConnectionConfig) {
        guard config.tlsMode != .disable,
              let serverName = config.tlsServerName,
              let host = config.host,
              let port = config.port
        else { return nil }
        self.serverName = serverName
        self.tunnelHost = host
        self.tunnelPort = port
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              space.host == tunnelHost, space.port == tunnelPort,
              let trust = space.serverTrust
        else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        if Self.evaluate(trust, serverName: serverName) {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    /// The default evaluation with only the name changed: the SSL policy for
    /// `serverName` replaces the one for the URL's host, and the anchors stay
    /// as they are. An IP address as the name matches only a certificate
    /// listing that address (observed on macOS 27.2 with SecTrust and a
    /// certificate for IP address 10.0.0.5).
    static func evaluate(_ trust: SecTrust, serverName: String) -> Bool {
        guard SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, serverName as CFString)) == errSecSuccess else {
            return false
        }
        return SecTrustEvaluateWithError(trust, nil)
    }
}
