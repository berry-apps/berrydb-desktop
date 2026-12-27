import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// How a connection in the "Automatic" setting comes to know its server, and
/// when it asks. The servers speak only the start of the protocol, and the
/// sign-in is a closure that notes what it was held to.
@Suite("Meeting a server", .serialized)
struct ServerMeetingTests {
    /// Leads to this Mac and is not taken for it, as the address of a server
    /// on the network is.
    private static let network = "127.1"

    /// Somebody signing in, who refuses the first `failures` times.
    private final class SignIns: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [ConnectionConfig] = []
        private let failures: Int
        init(failures: Int = 0) { self.failures = failures }

        struct Refused: Error {}
        var configs: [ConnectionConfig] { lock.withLock { made } }

        func connect(_ config: ConnectionConfig) throws -> Int {
            try config.checkTLSChoice()
            let number = lock.withLock {
                made.append(config)
                return made.count
            }
            guard number > failures else { throw Refused() }
            return number
        }
    }

    private func config(
        _ port: Int, _ recognition: ServerRecognition?, driver: DriverID = .postgres, host: String = network,
        throughSSHTunnel: Bool = false, more: [String]? = nil, asksForTLS: Bool = false
    ) -> ConnectionConfig {
        var config = ConnectionConfig(
            driver: driver, name: "db", host: throughSSHTunnel ? "127.0.0.1" : host, port: port, username: "berry",
            password: "secret", additionalHosts: more, throughSSHTunnel: throughSSHTunnel,
            tlsServerName: throughSSHTunnel ? host : nil)
        config.recognition = recognition
        config.asksForTLS = asksForTLS
        return config
    }

    /// What the server is known as after a sign-in, or what is asked.
    private enum Outcome {
        case met(ServerRecognition?)
        case asks(ServerQuestion)
        case failed

        var known: KnownServer? { if case .met(let recognition) = self { recognition?.known } else { nil } }
        var question: ServerQuestion? { if case .asks(let question) = self { question } else { nil } }
    }

    private func meet(_ config: ConnectionConfig, _ signIns: SignIns = SignIns(), isAttended: Bool = true) async throws -> Outcome {
        try await within {
            do {
                let (_, met) = try await config.meetingServer(isAttended: isAttended) { try signIns.connect($0) }
                return .met(met.recognition)
            } catch let question as ServerQuestion {
                return .asks(question)
            } catch {
                return .failed
            }
        }
    }

    private func withSelfSigned<T>(_ body: (Int, KnownServer) async throws -> T) async throws -> T {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let own = ca.asSelfSignedServer
        let server = try await TLSStubServer(certPath: own.certPath, keyPath: own.keyPath, prelude: .postgres)
        let certificate = try TestCertificateAuthority.chain(own.certPath)[0]
        let result = try await body(server.port, .trusted([TrustedCertificate(certificate: certificate, authority: certificate, name: nil)]))
        await server.stop()
        return result
    }

    private func withoutTLS<T>(_ body: (Int) async throws -> T) async throws -> T {
        let server = try await PlainStubServer(answer: "N")
        defer { server.stop() }
        return try await body(server.port)
    }

    // MARK: - A new connection

    @Test("On a network a certificate that cannot be verified is asked about before the sign-in", arguments: [true, false])
    func newWithCertificate(isAttended: Bool) async throws {
        try await withSelfSigned { port, trusted in
            let signIns = SignIns()
            let question = try #require(try await meet(config(port, .new), signIns, isAttended: isAttended).question)

            #expect(question.answer == trusted)
            #expect(!question.isAlarming && !question.isAnotherCertificate)
            #expect(question.server == "\(Self.network):\(port)")
            #expect(signIns.configs.isEmpty)
            // The answer is what connects from then on, without a question.
            #expect(try await meet(config(port, .known(trusted)), signIns).known == trusted)
            #expect(signIns.configs.map(\.tlsMode) == [.verifyFull])
        }
    }

    @Test("On a network a server without TLS is asked about before the sign-in")
    func newWithoutTLS() async throws {
        try await withoutTLS { port in
            let signIns = SignIns()
            let question = try #require(try await meet(config(port, .new), signIns).question)

            #expect(question.finding == .withoutTLS)
            #expect(question.answer == .withoutTLS)
            #expect(signIns.configs.isEmpty)
        }
    }

    @Test("On this Mac and through an SSH tunnel nothing is asked", arguments: [true, false])
    func newNearby(throughSSHTunnel: Bool) async throws {
        let host = throughSSHTunnel ? "db.example.test" : "localhost"
        try await withSelfSigned { port, trusted in
            let known = try await meet(config(port, .new, host: host, throughSSHTunnel: throughSSHTunnel)).known
            #expect(known == (throughSSHTunnel ? trusted : .unchecked))
        }
        try await withoutTLS { port in
            let known = try await meet(config(port, .new, host: host, throughSSHTunnel: throughSSHTunnel)).known
            #expect(known == .withoutTLS)
        }
    }

    // MARK: - A CA file saved with the connection

    /// "Verify CA" takes the certificate whatever its name is. "Verify
    /// certificate" does so where it has the name of the host.
    @Test("A saved CA file is used before anybody is asked, and stays", arguments: [TLSMode.verifyCA, .verifyFull], [true, false])
    func savedFile(mode: TLSMode, isAttended: Bool) async throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let other = try TestCertificateAuthority()
        defer { other.remove() }
        let leaf = try ca.issue("db", subjectAltName: "DNS:db.example.test")
        let server = try await TLSStubServer(certPath: leaf.certPath, keyPath: leaf.keyPath, prelude: .postgres)
        func saved(_ path: String, name: String = Self.network) -> ConnectionConfig {
            var config = ConnectionConfig(
                driver: .postgres, name: "db", host: name == Self.network ? name : "127.0.0.1", port: server.port, username: "berry",
                password: "secret", tlsMode: mode, caCertPath: path, throughSSHTunnel: name != Self.network,
                tlsServerName: name == Self.network ? nil : name)
            config.recognition = .new
            return config
        }

        var vouched = [saved(ca.caPath, name: "db.example.test")]
        if mode == .verifyCA { vouched.append(saved(ca.caPath)) }
        for config in vouched {
            let signIns = SignIns()
            guard case .met(nil) = try await meet(config, signIns, isAttended: isAttended) else {
                Issue.record("asked, failed or remembered")
                continue
            }
            let used = try #require(signIns.configs.first)
            #expect(used.tlsMode == mode && used.caCertPath == ca.caPath && signIns.configs.count == 1)
            let open = config.recognising(as: used)
            #expect(open.recognition == nil && open.tlsMode == mode && open.caCertPath == ca.caPath)
        }
        for config in [saved(other.caPath), saved("/no-such-file")] + (mode == .verifyFull ? [saved(ca.caPath)] : []) {
            let signIns = SignIns()
            #expect(try await meet(config, signIns, isAttended: isAttended).question != nil)
            #expect(signIns.configs.isEmpty)
        }
        await server.stop()
    }

    // MARK: - An address that asks for encryption

    /// The same servers as in `newNearby`, which asks nothing.
    @Test("Where the address asks for encryption, a server without it is a question everywhere", arguments: [true, false], [true, false])
    func askedFor(throughSSHTunnel: Bool, isAttended: Bool) async throws {
        let host = throughSSHTunnel ? "db.example.test" : "localhost"
        func asking(_ port: Int, _ recognition: ServerRecognition) -> ConnectionConfig {
            config(port, recognition, host: host, throughSSHTunnel: throughSSHTunnel, asksForTLS: true)
        }
        try await withoutTLS { port in
            let signIns = SignIns()
            let question = try #require(try await meet(asking(port, .new), signIns, isAttended: isAttended).question)

            #expect(question.finding == .withoutTLS && question.answer == .withoutTLS)
            #expect(question.addressAsksForTLS && !question.isAlarming)
            #expect(signIns.configs.isEmpty)
            // Once the person agreed, nothing is asked any more.
            let answered = asking(port, .known(question.answer))
            #expect(try await meet(answered, signIns, isAttended: isAttended).known == .withoutTLS)
            #expect(signIns.configs.map(\.tlsMode) == [.disable])
        }
        try await withSelfSigned { port, trusted in
            let known = try await meet(asking(port, .new), isAttended: isAttended).known
            #expect(known == (throughSSHTunnel ? trusted : .unchecked))
        }
    }

    @Test("A server on this Mac that no longer has TLS is asked about where the address asks for it")
    func askedForAndGone() async throws {
        try await withoutTLS { port in
            let signIns = SignIns(failures: 1)
            let here = config(port, .known(.unchecked), host: "localhost", asksForTLS: true)
            let question = try #require(try await meet(here, signIns).question)
            #expect(question.isOnThisMac && !question.isAlarming)
            #expect(signIns.configs.map(\.tlsMode) == [.require])
        }
    }

    // MARK: - A connection from before

    @Test("A connection saved before goes on, and what its server offers is remembered")
    func earlier() async throws {
        try await withSelfSigned { port, trusted in
            let known = try await meet(config(port, .earlier)).known
            #expect(known == trusted)
        }
        try await withoutTLS { port in
            #expect(try await meet(config(port, .earlier)).known == .withoutTLS)
            // Without a person it connects as it always did.
            guard case .met(.earlier) = try await meet(config(port, .earlier), isAttended: false) else {
                Issue.record("asked, failed or remembered")
                return
            }
        }
    }

    /// One member of the replica set is down, which says nothing about TLS.
    @Test("A replica set without TLS goes on with one of its hosts down")
    func earlierReplicaSet() async throws {
        let server = try await PlainStubServer.mongoDB()
        defer { server.stop() }
        let down = try await PlainStubServer(answer: nil)
        down.stop()
        let signIns = SignIns()
        let saved = config(down.port, .earlier, driver: .mongodb, more: ["\(Self.network):\(server.port)"])

        #expect(try await meet(saved, signIns).known == .withoutTLS)
        #expect(signIns.configs.map(\.tlsMode) == [.disable])
    }

    // MARK: - A change

    @Test("A server that no longer offers TLS is asked about, and is not signed in to without it")
    func tlsIsGone() async throws {
        try await withoutTLS { port in
            for before in [KnownServer.verified, .trusted([TrustedCertificate(certificate: Data([1]), authority: nil, name: nil)])] {
                let signIns = SignIns(failures: 1)
                let question = try #require(try await meet(config(port, .known(before)), signIns).question)
                #expect(question.before == before)
                #expect(question.isAlarming)
                #expect(signIns.configs.map(\.tlsMode) == [.verifyFull])
            }
        }
    }

    @Test("Another certificate is asked about, also behind a tunnel, and not on this Mac")
    func certificateChanged() async throws {
        let old = KnownServer.trusted([TrustedCertificate(certificate: Data([1]), authority: nil, name: nil)])
        try await withSelfSigned { port, trusted in
            let question = try #require(try await meet(config(port, .known(old)), SignIns(failures: 1)).question)
            #expect(question.answer == .trusted(old.certificates + trusted.certificates))
            #expect(question.before == old && question.isAnotherCertificate && !question.isAlarming)
            let tunneled = config(port, .known(old), host: "db.example.test", throughSSHTunnel: true)
            #expect(try await meet(tunneled, SignIns(failures: 1)).question != nil)
            let here = config(port, .known(.verified), host: "localhost")
            #expect(try await meet(here, SignIns(failures: 1)).known == .unchecked)
        }
    }

    @Test("Each node of a cluster is asked about once")
    func severalNodes() async throws {
        try await withSelfSigned { port, first in
            try await withSelfSigned { otherPort, _ in
                let question = try #require(try await meet(config(otherPort, .known(first)), SignIns(failures: 1)).question)
                #expect(question.isAnotherCertificate && question.answer.certificates.count == 2)
                for port in [port, otherPort] {
                    #expect(try await meet(config(port, .known(question.answer))).known == question.answer)
                }
            }
        }
    }

    @Test("A server that is not checked is always encrypted, and asked about when TLS is gone")
    func withoutACheck() async throws {
        let known = KnownServer.encryptedOnly(subject: nil)
        try await withSelfSigned { port, _ in
            for isAttended in [true, false] {
                let signIns = SignIns()
                let met = try await meet(config(port, .known(known)), signIns, isAttended: isAttended).known
                #expect(met == known)
                #expect(signIns.configs.map(\.tlsMode) == [.require])
            }
        }
        try await withoutTLS { port in
            let signIns = SignIns()
            let question = try #require(try await meet(config(port, .known(known)), signIns).question)
            #expect(question.isAlarming && signIns.configs.isEmpty)
        }
    }

    /// The certificates of `TestCertificateAuthority` have one subject, as
    /// those have that a server makes at each start.
    @Test("A server that makes new certificates is asked about once")
    func newCertificateAtEachStart() async throws {
        try await withSelfSigned { _, first in
            try await withSelfSigned { port, second in
                let question = try #require(try await meet(config(port, .known(first)), SignIns(failures: 1)).question)
                let answer = try #require(question.answerForNewOnes)
                #expect(answer == .encryptedOnly(subject: second.certificates[0].ownSubject))
                #expect(try await meet(config(port, .known(answer))).known == answer)
                let other = config(port, .known(.encryptedOnly(subject: Data([1]))))
                #expect(try await meet(other).question != nil)
            }
        }
    }

    @Test("A certificate a driver cannot be held to leaves a way on")
    func cannotBeHeld() async throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        // Neither the authority nor a name is there to check.
        let leaf = try ca.issue("leaf", subjectAltName: "IP:10.0.0.9")
        let server = try await TLSStubServer(certPath: leaf.certPath, keyPath: leaf.keyPath, prelude: .none)
        let new = config(server.port, .new, driver: .redis)
        let question = try #require(try await meet(new).question)
        await server.stop()
        #expect(question.isWithoutCheck && question.answer == .encryptedOnly(subject: nil))
    }

    @Test("A refused password stays what it is when the server has not changed")
    func otherFailure() async throws {
        try await withSelfSigned { port, trusted in
            let signIns = SignIns(failures: 5)
            guard case .failed = try await meet(config(port, .known(trusted)), signIns) else {
                Issue.record("asked or connected")
                return
            }
            #expect(signIns.configs.count == 1)
        }
    }

    @Test("A server that has TLS by now is not signed in to without it")
    func tlsAppeared() async throws {
        try await withSelfSigned { port, _ in
            let signIns = SignIns()
            let question = try #require(try await meet(config(port, .known(.withoutTLS)), signIns).question)
            #expect(!question.isAlarming)
            #expect(signIns.configs.isEmpty)
        }
    }

    // MARK: - A choice

    @Test("A mode chosen by hand is used as it is", arguments: TLSMode.allCases)
    func chosen(mode: TLSMode) async throws {
        let chosen = ConnectionConfig(driver: .postgres, name: "db", host: Self.network, port: 1, tlsMode: mode, caCertPath: "/ca.pem")
        let signIns = SignIns()
        guard case .met(nil) = try await meet(chosen, signIns) else {
            Issue.record("asked, failed or remembered")
            return
        }
        #expect(signIns.configs.map(\.tlsMode) == [mode])
    }
}
