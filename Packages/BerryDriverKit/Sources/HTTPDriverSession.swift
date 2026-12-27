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
    /// The most bytes of an answer that are read, decompressed.
    private let answerLimit: Int

    /// The largest answer the drivers ask for is a page of 1000 points of
    /// Qdrant. With vectors of 4096 numbers, at up to 20 bytes each, it has
    /// about 80 MB.
    static let longestAnswer = 256 << 20

    /// A session for requests to `endpoint`, the base URL the driver built
    /// from `config`. Throws when the profile's CA file is unusable.
    public init(config: ConnectionConfig, endpoint: URL) throws {
        let configuration = URLSessionConfiguration.ephemeral
        // The tunnel takes connections of this process only. A proxy set in
        // System Settings is another one, also where it runs on this Mac.
        if config.throughSSHTunnel { configuration.connectionProxyDictionary = [:] }
        let host = endpoint.host ?? ""
        if let trust = try ServerTrust.custom(for: config, dialedHost: host) {
            guard !host.isEmpty else {
                throw DriverError.connectionFailed("The address names no host whose certificate could be checked")
            }
            let delegate = ServerTrustDelegate(trust: trust)
            urlSession = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        } else {
            urlSession = URLSession(configuration: configuration)
        }
        owned = true
        answerLimit = Self.longestAnswer
    }

    /// Sends through `session`, which stays the caller's to invalidate. Tests
    /// pass a session with a stub URLProtocol here.
    public convenience init(session: URLSession) {
        self.init(session: session, answerLimit: HTTPDriverSession.longestAnswer)
    }

    package init(session: URLSession, answerLimit: Int) {
        urlSession = session
        owned = false
        self.answerLimit = answerLimit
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
    ///
    /// An answer longer than `answerLimit` ends with
    /// `URLError.dataLengthExceedsMaximum` as soon as that shows.
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await HTTPAnswerReader(limit: answerLimit).answer(to: request, in: urlSession)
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
            let session = HTTPDriverSession(connectingLike: self)
            return try await session.data(for: request)
        }
    }

    private init(connectingLike other: HTTPDriverSession) {
        let session = other.urlSession
        urlSession = URLSession(configuration: session.configuration, delegate: session.delegate, delegateQueue: nil)
        owned = true
        answerLimit = other.answerLimit
    }

    /// Whether `response` is a redirect that `data(for:)` did not follow.
    public static func isRedirect(_ response: HTTPURLResponse) -> Bool {
        (300...399).contains(response.statusCode)
    }

    deinit {
        if owned { urlSession.finishTasksAndInvalidate() }
    }
}

/// Reads the answer to one request, piece by piece as it arrives.
/// `URLSession.data(for:)` would collect an answer of any length.
///
/// The bytes are used only on the session's delegate queue, which is serial.
/// The end of the task can come there before the caller waits for it, since a
/// cancel ends a task that has not started, so `lock` protects both sides.
final class HTTPAnswerReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private typealias Answer = (Data, URLResponse)

    private let limit: Int
    private var answer = Data()
    private var isTooLong = false
    private let lock = NSLock()
    private var waiting: CheckedContinuation<Answer, any Error>?
    private var ended: Result<Answer, any Error>?

    init(limit: Int) {
        self.limit = limit
    }

    func answer(to request: URLRequest, in session: URLSession) async throws -> (Data, URLResponse) {
        let task = session.dataTask(with: request)
        task.delegate = self
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                wait(with: continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func wait(with continuation: CheckedContinuation<Answer, any Error>) {
        let result = lock.withLock {
            if ended == nil { waiting = continuation }
            return ended
        }
        if let result { continuation.resume(with: result) }
    }

    /// Only the first end counts.
    private func end(with result: Result<Answer, any Error>) {
        let continuation: CheckedContinuation<Answer, any Error>? = lock.withLock {
            guard ended == nil else { return nil }
            ended = result
            defer { waiting = nil }
            return waiting
        }
        continuation?.resume(with: result)
    }

    /// Answers every redirect with `nil`, which delivers the redirect
    /// response itself as the task's response
    /// (https://developer.apple.com/documentation/foundation/urlsessiontaskdelegate/urlsession(_:task:willperformhttpredirection:newrequest:completionhandler:)).
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    /// The bytes are decompressed already (observed on macOS 27.3).
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !isTooLong else { return }
        guard data.count <= limit - answer.count else {
            isTooLong = true
            answer = Data()
            dataTask.cancel()
            return
        }
        answer.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let result: Result<Answer, any Error> = if isTooLong {
            .failure(URLError(.dataLengthExceedsMaximum))
        } else if let error {
            .failure(error)
        } else if let response = task.response {
            .success((answer, response))
        } else {
            .failure(URLError(.badServerResponse))
        }
        end(with: result)
    }
}

/// Evaluates `trust` for the certificate of every server the session reaches
/// and leaves the other challenges, such as a client-certificate request, to
/// the default handling.
///
/// The host of a challenge is not compared with that of the endpoint. The
/// session has one endpoint and follows no redirect, and a host has several
/// spellings: URLSession reports a challenge for `https://LOCALHOST/` with
/// the host `localhost` (observed on macOS 27.2). The default handling
/// trusts the system roots instead of the CA file, so no spelling leads
/// there; `trust` holds the name that the certificate must list.
///
/// A proxy of the system's settings that speaks TLS shows a certificate of
/// its own, which the profile says nothing about. The server behind it is
/// still checked here.
final class ServerTrustDelegate: NSObject, URLSessionDelegate, Sendable {
    let trust: ServerTrust

    init(trust: ServerTrust) {
        self.trust = trust
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, !space.isProxy() else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        if let serverTrust = space.serverTrust, trust.evaluate(serverTrust) {
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
