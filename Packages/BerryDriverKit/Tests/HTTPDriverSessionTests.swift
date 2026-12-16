import BerryDriverTestKit
import Foundation
import Security
import Testing

@testable import BerryDriverKit

@Suite("HTTP driver session certificate check")
struct HTTPDriverSessionTests {
    private let profile = ConnectionConfig(driver: .elasticsearch, name: "es", host: "search.example.test", port: 9200, tlsMode: .verifyFull)
    private let tunnelEndpoint = URL(string: "https://127.0.0.1:6000")!
    private let directEndpoint = URL(string: "https://search.example.test:9200")!

    private func tunneled(_ config: ConnectionConfig) -> ConnectionConfig {
        config.replacingEndpoint(host: "127.0.0.1", port: 6000)
    }

    /// Reads the delegate while the session is still alive. A temporary
    /// session can be released as soon as `urlSession` is read, and its
    /// deinit invalidates the URLSession, which then drops its delegate:
    /// on the CI runner that left `delegate` nil before it was read.
    private func sessionDelegate(_ config: ConnectionConfig, _ endpoint: URL) throws -> URLSessionDelegate? {
        let session = try HTTPDriverSession(config: config, endpoint: endpoint)
        return withExtendedLifetime(session) { session.urlSession.delegate }
    }

    private func trustDelegate(_ config: ConnectionConfig, _ endpoint: URL) throws -> ServerTrustDelegate? {
        try sessionDelegate(config, endpoint) as? ServerTrustDelegate
    }

    @Test("A tunneled TLS config or a CA file gets a trust delegate, nothing else does")
    func delegateOnlyWhenNeeded() throws {
        #expect(try sessionDelegate(profile, directEndpoint) == nil)
        let delegate = try #require(
            try trustDelegate(tunneled(profile), tunnelEndpoint)
        )
        #expect(delegate.trust.serverName == "search.example.test")
        #expect(delegate.host == "127.0.0.1")
        #expect(delegate.port == 6000)
        let plain = ConnectionConfig(driver: .elasticsearch, name: "es", host: "search.example.test", port: 9200, tlsMode: .disable)
        #expect(try sessionDelegate(tunneled(plain), URL(string: "http://127.0.0.1:6000")!) == nil)
    }

    @Test("A direct verifying config with a CA file gets a delegate for its endpoint")
    func directCAFileGetsDelegate() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let config = ConnectionConfig(
            driver: .elasticsearch, name: "es", host: "search.example.test", port: 9200, tlsMode: .verifyFull, caCertPath: ca.caPath
        )
        let delegate = try #require(
            try trustDelegate(config, directEndpoint)
        )
        #expect(delegate.host == "search.example.test")
        #expect(delegate.port == 9200)
        #expect(delegate.trust.anchors?.count == 1)
    }

    @Test("An endpoint without a port is matched on the scheme's port")
    func defaultPort() throws {
        let delegate = try #require(
            try HTTPDriverSession(config: tunneled(profile), endpoint: URL(string: "https://127.0.0.1")!).urlSession.delegate
                as? ServerTrustDelegate
        )
        #expect(delegate.port == 443)
    }

    @Test("An unreadable CA file fails instead of trusting the system roots")
    func unreadableCAFileThrows() {
        let config = ConnectionConfig(
            driver: .elasticsearch, name: "es", host: "search.example.test", port: 9200, tlsMode: .verifyFull,
            caCertPath: "/nonexistent/ca.pem"
        )
        #expect(throws: DriverError.self) { try HTTPDriverSession(config: config, endpoint: directEndpoint) }
    }

    /// URLSession holds its delegate until invalidated, so a session that
    /// was never invalidated would keep the delegate alive forever.
    @Test("Dropping the last reference releases the trust delegate")
    func releasesDelegate() async throws {
        weak var delegate: URLSessionDelegate?
        do {
            let session = try HTTPDriverSession(config: tunneled(profile), endpoint: tunnelEndpoint)
            delegate = session.urlSession.delegate
            #expect(delegate != nil)
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while delegate != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(delegate == nil)
    }

    @Test("A session passed in is left for its owner to invalidate")
    func borrowedSessionStaysValid() async throws {
        let urlSession = URLSession(configuration: .ephemeral)
        defer { urlSession.invalidateAndCancel() }
        do { _ = HTTPDriverSession(session: urlSession) }
        // A task in an invalidated session would raise an exception here.
        urlSession.dataTask(with: URL(string: "http://127.0.0.1:9/")!).cancel()
    }

    @Test("URLSession finds the delegate's server-trust method")
    func witnessesTheObjectiveCRequirement() throws {
        let delegate = try #require(
            try trustDelegate(tunneled(profile), tunnelEndpoint)
        )
        #expect(delegate.responds(to: #selector(URLSessionDelegate.urlSession(_:didReceive:completionHandler:))))
    }

    private func answer(_ delegate: ServerTrustDelegate, host: String, port: Int, trust: SecTrust?) -> Outcome {
        let space: URLProtectionSpace = if let trust {
            TrustProtectionSpace(host: host, port: port, trust: trust)
        } else {
            URLProtectionSpace(
                host: host, port: port, protocol: "https", realm: nil,
                authenticationMethod: NSURLAuthenticationMethodServerTrust
            )
        }
        let challenge = URLAuthenticationChallenge(
            protectionSpace: space, proposedCredential: nil, previousFailureCount: 0,
            failureResponse: nil, error: nil, sender: NoSender()
        )
        let outcome = Outcome()
        delegate.urlSession(URLSession(configuration: .ephemeral), didReceive: challenge) { disposition, credential in
            outcome.disposition = disposition
            outcome.credential = credential
            outcome.calls += 1
        }
        return outcome
    }

    @Test("A challenge from anywhere but the endpoint gets the default handling")
    func otherHostsDefault() throws {
        let delegate = try #require(
            try trustDelegate(tunneled(profile), tunnelEndpoint)
        )
        #expect(answer(delegate, host: "elsewhere.example.test", port: 6000, trust: nil).disposition == .performDefaultHandling)
    }

    @Test("A challenge from the tunnel is accepted only for a certificate naming the profile's host")
    func tunnelChallenge() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let leaf = try ca.issue("leaf", subjectAltName: "DNS:search.example.test")
        func outcome(profileHost: String) throws -> Outcome {
            let profile = ConnectionConfig(
                driver: .elasticsearch, name: "es", host: profileHost, port: 9200, tlsMode: .verifyFull, caCertPath: ca.caPath
            )
            let delegate = try #require(
                try trustDelegate(tunneled(profile), tunnelEndpoint)
            )
            return answer(delegate, host: "127.0.0.1", port: 6000, trust: try TestCertificateAuthority.serverTrust(leafPath: leaf.certPath, dialedHost: "127.0.0.1"))
        }
        let accepted = try outcome(profileHost: "search.example.test")
        #expect(accepted.disposition == .useCredential)
        #expect(accepted.credential != nil)
        #expect(accepted.calls == 1)
        let rejected = try outcome(profileHost: "other.example.test")
        #expect(rejected.disposition == .cancelAuthenticationChallenge)
        #expect(rejected.credential == nil)
        #expect(rejected.calls == 1)
    }

    @Test("A direct challenge is accepted only for a certificate from the profile's CA file")
    func directChallengeUsesCAFile() throws {
        let ca = try TestCertificateAuthority()
        let other = try TestCertificateAuthority()
        defer { ca.remove(); other.remove() }
        let config = ConnectionConfig(
            driver: .elasticsearch, name: "es", host: "search.example.test", port: 9200, tlsMode: .verifyFull, caCertPath: ca.caPath
        )
        let delegate = try #require(
            try trustDelegate(config, directEndpoint)
        )
        let leaf = try ca.issue("leaf", subjectAltName: "DNS:search.example.test")
        let foreign = try other.issue("leaf", subjectAltName: "DNS:search.example.test")
        let trusted = try TestCertificateAuthority.serverTrust(leafPath: leaf.certPath, dialedHost: "search.example.test")
        let untrusted = try TestCertificateAuthority.serverTrust(leafPath: foreign.certPath, dialedHost: "search.example.test")
        #expect(answer(delegate, host: "search.example.test", port: 9200, trust: trusted).disposition == .useCredential)
        #expect(answer(delegate, host: "search.example.test", port: 9200, trust: untrusted).disposition == .cancelAuthenticationChallenge)
    }

    /// A real handshake through URLSession, so the delegate is shown to be
    /// asked for the endpoint it was made for.
    @Test("A request succeeds only against a server with a certificate from the CA file")
    func requestUsesCAFile() async throws {
        let ca = try TestCertificateAuthority()
        let other = try TestCertificateAuthority()
        defer { ca.remove(); other.remove() }
        func status(_ issuer: TestCertificateAuthority) async throws -> Int? {
            let leaf = try issuer.issue("localhost", subjectAltName: "DNS:localhost")
            let server = try await TestTLSServer(certPath: leaf.certPath, keyPath: leaf.keyPath, http: true)
            defer { server.stop() }
            let endpoint = try #require(URL(string: "https://localhost:\(server.port)/"))
            let config = ConnectionConfig(
                driver: .elasticsearch, name: "es", host: "localhost", port: server.port, tlsMode: .verifyFull, caCertPath: ca.caPath
            )
            let session = try HTTPDriverSession(config: config, endpoint: endpoint)
            let response = try? await session.data(for: URLRequest(url: endpoint)).1
            return (response as? HTTPURLResponse)?.statusCode
        }
        #expect(try await status(ca) == 200)
        #expect(try await status(other) == nil)
    }

    /// URLSession reports the challenge's host in lower case whatever case
    /// the URL spells it in, so the delegate has to match it regardless.
    @Test("A host spelled in upper case still trusts only the CA file")
    func mixedCaseHostUsesCAFile() async throws {
        let ca = try TestCertificateAuthority()
        let other = try TestCertificateAuthority()
        defer { ca.remove(); other.remove() }
        func status(_ issuer: TestCertificateAuthority) async throws -> Int? {
            let leaf = try issuer.issue("localhost", subjectAltName: "DNS:localhost")
            let server = try await TestTLSServer(certPath: leaf.certPath, keyPath: leaf.keyPath, http: true)
            defer { server.stop() }
            let endpoint = try #require(URL(string: "https://LOCALHOST:\(server.port)/"))
            let config = ConnectionConfig(
                driver: .elasticsearch, name: "es", host: "LOCALHOST", port: server.port, tlsMode: .verifyFull, caCertPath: ca.caPath
            )
            let session = try HTTPDriverSession(config: config, endpoint: endpoint)
            let response = try? await session.data(for: URLRequest(url: endpoint)).1
            return (response as? HTTPURLResponse)?.statusCode
        }
        #expect(try await status(ca) == 200)
        #expect(try await status(other) == nil)
    }

    @Test("A challenge matches the endpoint's host in any case")
    func challengeHostIgnoresCase() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let config = ConnectionConfig(
            driver: .elasticsearch, name: "es", host: "Search.Example.Test", port: 9200, tlsMode: .verifyFull, caCertPath: ca.caPath
        )
        let endpoint = try #require(URL(string: "https://Search.Example.Test:9200"))
        let delegate = try #require(
            try trustDelegate(config, endpoint)
        )
        let leaf = try ca.issue("leaf", subjectAltName: "DNS:search.example.test")
        let trust = try TestCertificateAuthority.serverTrust(leafPath: leaf.certPath, dialedHost: "search.example.test")
        #expect(answer(delegate, host: "search.example.test", port: 9200, trust: trust).disposition == .useCredential)
    }
}

private final class Outcome: @unchecked Sendable {
    var disposition: URLSession.AuthChallengeDisposition?
    var credential: URLCredential?
    var calls = 0
}

/// URLSession fills in `serverTrust` from the handshake; a test supplies it.
private final class TrustProtectionSpace: URLProtectionSpace, @unchecked Sendable {
    private let trust: SecTrust

    init(host: String, port: Int, trust: SecTrust) {
        self.trust = trust
        super.init(
            host: host, port: port, protocol: "https", realm: nil,
            authenticationMethod: NSURLAuthenticationMethodServerTrust
        )
    }

    required init?(coder: NSCoder) { nil }

    override var serverTrust: SecTrust? { trust }
}

private final class NoSender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
}
