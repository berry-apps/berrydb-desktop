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

    /// Sends `request` without following redirects: a 3xx comes back as the
    /// response, and each driver turns it into an error. Without a delegate,
    /// URLSession follows a 302 to an absolute URL on another host, which
    /// takes the request out of an SSH tunnel. Observed on macOS 27.2 with
    /// two loopback listeners: the redirected GET reached the other host
    /// still carrying the `api-key` and `X-Amz-Security-Token` headers,
    /// while `Authorization` was dropped. LibSQL refuses redirects the same
    /// way. The delegate is the task's, not the session's, so a session
    /// passed in by a test refuses redirects too; the session's own
    /// delegate still answers server-trust challenges, observed on macOS
    /// 27.2 with `requestUsesCAFile` in the tests.
    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await urlSession.data(for: request, delegate: RedirectRefusingDelegate.shared)
    }

    /// Sends `request`, and once more when its connection goes and `effect`
    /// allows it. Throws `DriverError` only.
    public func data(for request: URLRequest, effect: HTTPRequestEffect) async throws -> (Data, URLResponse) {
        try await effect.send(request) { request, onNewConnection in
            guard onNewConnection else { return try await data(for: request) }
            // A session of its own: after `flush`, which Apple documents to
            // open a new connection for later requests, a second request
            // still took another idle connection of the pool in 49 of 50 runs
            // on macOS 27.3.
            let session = HTTPDriverSession(connectingLike: urlSession)
            return try await session.data(for: request)
        }
    }

    private init(connectingLike other: URLSession) {
        urlSession = URLSession(configuration: other.configuration, delegate: other.delegate, delegateQueue: nil)
        owned = true
    }

    /// Whether `response` is a redirect that `data(for:)` did not follow.
    public static func isRedirect(_ response: HTTPURLResponse) -> Bool {
        (300...399).contains(response.statusCode)
    }

    deinit {
        if owned { urlSession.finishTasksAndInvalidate() }
    }
}

/// Answers every redirect with `nil`, which per Apple's documentation of
/// `urlSession(_:task:willPerformHTTPRedirection:newRequest:completionHandler:)`
/// delivers the redirect response itself as the task's response
/// (https://developer.apple.com/documentation/foundation/urlsessiontaskdelegate/urlsession(_:task:willperformhttpredirection:newrequest:completionhandler:)).
final class RedirectRefusingDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = RedirectRefusingDelegate()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Evaluates `trust` on server-trust challenges from the driver's endpoint
/// and leaves every other challenge, such as a client-certificate request,
/// to the default handling.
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
