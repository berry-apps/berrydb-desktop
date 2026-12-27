import BerryDataSourceKit
import BerryDriverKit
import Foundation
import Network
import Security

/// Byte-level transport for the MongoDB wire protocol — abstracted so tests
/// can substitute a scripted fake instead of a real socket (mirrors how
/// `QdrantStubURLProtocol` substitutes for `URLSession`,
/// `MongoWireClient` is the only caller; it owns all framing.
protocol MongoTransport: Sendable {
    func connect() async throws
    func send(_ data: Data) async throws
    /// Reads exactly `count` bytes, waiting for them to arrive; throws if the
    /// connection closes or errors before `count` bytes are available.
    func receive(exactly count: Int) async throws -> Data
    func close() async
}

/// The server ended the TLS handshake without a TLS record of its own: it
/// does not speak TLS on this port.
struct ServerWithoutTLS: Error {}

/// `NWConnection`-backed TCP transport (`Network.framework` — an Apple
/// platform framework, not a new SwiftPM dependency; same zero-vendored-
/// dependency shape as `BerryDriverQdrant`'s `URLSession` client). No
/// SwiftNIO here on purpose, even though Postgres/MySQL already pull it in
/// transitively — keeping this driver's own dependency footprint independent
/// of that.
///
/// TLS is on or off for one socket: MongoDB's wire protocol has no in-band
/// "try TLS, fall back to plaintext on the same connection" negotiation the
/// way Postgres's `SSLRequest` byte does. "Prefer" therefore takes two
/// sockets: `connect()` reports a server that does not speak TLS as
/// `ServerWithoutTLS`, and `MongoWireClient` dials again without it. `prefer`
/// and `require` verify the certificate fully against the system roots;
/// verify-ca skips only the name check, and in the verifying modes the
/// profile's CA file replaces the system roots (`ServerTrust`). Client
/// certificates are not wired in yet, same not-yet-done bucket as SRV DNS
/// lookup and x.509 client-cert auth.
final class MongoSocketTransport: MongoTransport, @unchecked Sendable {
    private let connection: NWConnection
    private let useTLS: Bool
    private let queue = DispatchQueue(label: "berrydb.mongo.transport")
    /// The name the server certificate is checked against when it is not
    /// `host`: the profile's host when `host` is the local end of an SSH
    /// tunnel. Nil checks `host`.
    let serverName: String?
    /// The certificate check when the default one does not fit the profile;
    /// nil keeps Network.framework's evaluation of the name sent.
    let trust: ServerTrust?

    /// The longest `connect()` waits for the TCP connection and the TLS
    /// handshake together. Network.framework sets no limit of its own on a
    /// handshake the server never answers: against a listener that accepted
    /// and stayed silent, `connect()` had not returned after 5 seconds
    /// (observed on macOS 27.2). Ten seconds is the default
    /// per-attempt connect timeout of SwiftNIO's `ClientBootstrap`
    /// (swift-nio 2.106.1), the limit the Redis driver uses as well.
    let connectTimeout: Duration

    init(
        host: String, port: Int, useTLS: Bool, serverName: String? = nil, trust: ServerTrust? = nil,
        connectTimeout: Duration = .seconds(10)
    ) {
        self.useTLS = useTLS
        self.serverName = serverName
        self.trust = trust
        self.connectTimeout = connectTimeout
        let parameters = Self.parameters(useTLS: useTLS, serverName: serverName, trust: trust)
        // The end of an SSH tunnel takes connections of this process only, and
        // a proxy is another one.
        parameters.preferNoProxies = host == "127.0.0.1"
        connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: UInt16(clamping: port)) ?? 27017,
            using: parameters
        )
    }

    /// `sec_protocol_options_set_tls_server_name` replaces the name taken
    /// from the endpoint for both SNI and the certificate check
    /// (https://developer.apple.com/documentation/security/sec_protocol_options_set_tls_server_name(_:_:)).
    /// Observed on macOS 27.2 against openssl s_server on 127.0.0.1: with
    /// the name db.example.test the client sent that name as SNI and
    /// evaluated trust with the SSL policy for it; with the name 10.0.0.5
    /// the server saw no SNI, which RFC 6066 rules out for an address, and
    /// the policy was for 10.0.0.5. SecTrust with the SSL policy for
    /// 10.0.0.5 accepted a certificate listing IP address 10.0.0.5 and
    /// rejected it for 10.0.0.6 and 127.0.0.1.
    ///
    /// A verify block replaces the default evaluation
    /// (https://developer.apple.com/documentation/security/sec_protocol_options_set_verify_block(_:_:_:)),
    /// so `trust` sets the policy and the anchors itself.
    static func parameters(useTLS: Bool, serverName: String?, trust: ServerTrust?) -> NWParameters {
        let tcp = keptAlive()
        guard useTLS else { return NWParameters(tls: nil, tcp: tcp) }
        let tls = NWProtocolTLS.Options()
        if let serverName {
            sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, serverName)
        }
        if let trust {
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, secTrust, complete in
                complete(trust.evaluate(sec_trust_copy_ref(secTrust).takeRetainedValue()))
            }, DispatchQueue(label: "berrydb.mongo.trust"))
        }
        return NWParameters(tls: tls, tcp: tcp)
    }

    /// A connection stays open while a person reads, and Azure Cosmos DB
    /// closes one that is idle for four minutes. Its connection string asks
    /// a pool to close sockets before that (`maxIdleTimeMS=120000`); this
    /// client has one socket and no pool, so it takes the other way the
    /// service names, TCP keepalive
    /// (https://learn.microsoft.com/en-us/azure/cosmos-db/mongodb/error-codes-solutions).
    /// The times are those of MongoDB's Python driver
    /// (https://github.com/mongodb/mongo-python-driver/blob/master/pymongo/pool_shared.py).
    private static func keptAlive() -> NWProtocolTCP.Options {
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 120
        tcp.keepaliveInterval = 10
        tcp.keepaliveCount = 9
        return tcp
    }

    /// What a failed connect is reported as. A MongoDB server without TLS
    /// ends a connection that opens with a ClientHello: it logs
    /// "SSL handshake received but server is started without SSL support"
    /// and closes the socket, and Network.framework reports the handshake as
    /// `errSSLClosedNoNotify`, -9816 (verified against MongoDB 7.0.50 and
    /// 9.0.9, and with the listener of `MongoTLSFallbackTests`).
    ///
    /// Nothing else counts as a server without TLS. A server that speaks TLS
    /// and cannot accept the ClientHello answers with an alert
    /// (https://www.rfc-editor.org/rfc/rfc8446#section-6.2), and a
    /// certificate is refused on this side. A connection reset during the
    /// handshake is what a firewall in front of a TLS server sends too, and
    /// neither of the two MongoDB versions was seen to send one.
    static func connectFailure(_ error: NWError, useTLS: Bool) -> any Error {
        guard useTLS, case .tls(let status) = error, status == errSSLClosedNoNotify else { return error }
        return ServerWithoutTLS()
    }

    func connect() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let box = ResumeOnce(continuation)
            connection.stateUpdateHandler = { [connection, useTLS] state in
                switch state {
                case .ready:
                    box.resume(.success(()))
                case .failed(let error):
                    box.resume(.failure(Self.connectFailure(error, useTLS: useTLS)))
                case .waiting(let error):
                    // `Network.framework` treats a refused/unreachable TCP
                    // connection as "waiting for the network path to become
                    // viable" (it will keep silently retrying forever), not
                    // `.failed` — Wi-Fi/cellular-switch resilience that makes
                    // sense for a long-lived app, but not for a one-shot
                    // "connect now" driver call. Empirically found: a bad
                    // host/port otherwise hung indefinitely instead of
 // failing fast ("Test connection" expectation, same
                    // as every other driver). Treat it as a hard failure and
                    // stop retrying.
                    connection.cancel()
                    box.resume(.failure(Self.connectFailure(error, useTLS: useTLS)))
                case .cancelled:
                    box.resume(.failure(DataSourceError.connectionFailed("Connection cancelled")))
                default:
                    break // .setup/.preparing — keep waiting for a terminal state
                }
            }
            connection.start(queue: queue)
            let (seconds, attoseconds) = connectTimeout.components
            let limit = Double(seconds) + Double(attoseconds) / 1e18
            let message = "No answer from the server within \(connectTimeout): "
                + "the connection or TLS handshake timed out"
            queue.asyncAfter(deadline: .now() + limit) { [connection] in
                // Resumed before `cancel()`, whose `.cancelled` state would
                // otherwise report a cancellation instead of the timeout.
                // A connection that is already ready stays open: the timer
                // and the state handler share `queue`, so a `false` here
                // means a terminal state came first.
                if box.resume(.failure(DataSourceError.connectionFailed(message))) {
                    connection.cancel()
                }
            }
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(
                content: data,
                completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            )
        }
    }

    func receive(exactly count: Int) async throws -> Data {
        guard count > 0 else { return Data() }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            // min == max forces the completion to wait for exactly `count`
            // bytes rather than returning early with a short read.
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let data, data.count == count else {
                    let detail = isComplete ? "connection closed" : "short read"
                    continuation.resume(throwing: DataSourceError.connectionLost(
                        "\(detail) while reading \(count) bytes"
                    ))
                    return
                }
                continuation.resume(returning: data)
            }
        }
    }

    func close() async {
        connection.cancel()
    }
}

/// `CheckedContinuation` may only resume once — `NWConnection.stateUpdateHandler`
/// can fire multiple times (`.preparing`, `.waiting`, ...) before a terminal
/// state, so this guards against a double-resume crash.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(_ continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }

    /// True when this call resumed the continuation, false when an earlier
    /// call already had.
    @discardableResult
    func resume(_ result: Result<Void, Error>) -> Bool {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        guard let c else { return false }
        switch result {
        case .success: c.resume()
        case .failure(let error): c.resume(throwing: error)
        }
        return true
    }
}
