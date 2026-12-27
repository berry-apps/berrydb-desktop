import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryTunnel

@Suite("SSH certificates")
struct SSHCertificateTests {
    private static let types = ["ed25519", "ecdsa-256", "ecdsa-384", "ecdsa-521", "rsa-2048"]

    private func config(
        key: String?, certificates: [String], user: String = "deploy", password: String? = nil
    ) -> SSHConfig {
        SSHConfig(
            host: "bastion.example", port: 22, username: user, password: password, privateKeyPath: key,
            certificatePaths: certificates)
    }

    /// The message a sign-in ends with, empty when it gets a credential.
    private func failure(_ ssh: SSHConfig) async -> String {
        do {
            _ = try await SSHTunnel.credential(for: ssh)
            return ""
        } catch {
            #expect(error is DriverError)
            return error.localizedDescription
        }
    }

    private func certificate(for ssh: SSHConfig) async throws -> SSHCertificate {
        let credential = try await SSHTunnel.credential(for: ssh)
        #expect(credential.prefersSystemSSH)
        return try #require(credential.systemIdentity?.certificate)
    }

    @Test(arguments: types)
    func whatACertificateSaysIsRead(type: String) throws {
        let files = try SSHTestCertificates()
        let key = try files.makeKey("me", type: type)
        let path = try files.sign(
            "me", identity: "ann@example", userNames: ["ann", "deploy"], validity: "20300102:20300304")
        #expect(path == SSHCertificate.usualPath(forKeyAt: key))
        let read = try SSHCertificate.read(atPath: path)
        #expect(read.identity == "ann@example")
        #expect(read.userNames == ["ann", "deploy"])
        #expect(read.isForUsers)
        let line = try String(contentsOfFile: files.authority, encoding: .utf8)
        let authorityBlob = try #require(SSHHostPublicKey.wireBlob(fromOpenSSHLine: line))
        let authority = try #require(SSHHostPublicKey(wireBlob: authorityBlob))
        #expect(read.authority == "ED25519 \(authority.fingerprint)")
        // ssh-keygen takes the days in local time.
        func date(month: Int, day: Int) -> Date? {
            Calendar(identifier: .gregorian).date(from: DateComponents(year: 2030, month: month, day: day))
        }
        #expect(read.validFrom == date(month: 1, day: 2))
        #expect(read.validUntil == date(month: 3, day: 4))

        #expect(read.belongs(toKeyAt: key) == true)
        let other = try files.makeKey("other", type: type)
        #expect(read.belongs(toKeyAt: other) == false)
        #expect(read.belongs(toKeyAt: files.path("gone")) == nil)
        // Cut short anywhere, it is no certificate.
        for length in 0..<read.blob.count { #expect(SSHCertificate(blob: Array(read.blob.prefix(length))) == nil) }
        #expect(SSHCertificate(blob: read.blob + [0]) == nil)
    }

    @Test func aCertificateCanHaveNoLimits() throws {
        let files = try SSHTestCertificates()
        try files.makeKey("me")
        let read = try SSHCertificate.read(atPath: try files.sign("me", userNames: [], validity: "always:forever"))
        #expect(read.validFrom == nil && read.validUntil == nil)
        #expect(read.userNames.isEmpty)
        #expect(read.problem() == nil)
    }

    /// The passphrase does not have to be typed to find out.
    @Test func anEncryptedKeyTellsWhichCertificateIsItsOwn() throws {
        let files = try SSHTestCertificates()
        let key = try files.makeKey("me", passphrase: "berrydb-test-only")
        let certificate = try SSHCertificate.read(atPath: try files.sign("me"))
        #expect(certificate.belongs(toKeyAt: key) == true)
    }

    @Test func aCertificateOutsideItsTimeIsRefusedBeforeAnythingElse() async throws {
        let files = try SSHTestCertificates()
        // Its passphrase is missing too, which is not asked for in vain.
        let key = try files.makeKey("me", passphrase: "berrydb-test-only")
        let path = try files.sign("me", validity: "20200101:20200203")
        let end = try #require(try SSHCertificate.read(atPath: path).validUntil)
        let expired = await failure(config(key: key, certificates: [path]))
        #expect(expired.contains(path))
        #expect(expired.contains("expired on \(SSHCertificate.text(for: end))"))
        // The one beside the key is found without being named.
        #expect(path == SSHCertificate.usualPath(forKeyAt: key))
        #expect(expired.contains("CertificateFile none"))
        let named = path + ".copy"
        try FileManager.default.copyItem(atPath: path, toPath: named)
        let chosen = await failure(config(key: key, certificates: [named]))
        #expect(chosen.contains("expired on") && !chosen.contains("CertificateFile none"))

        try files.sign("me", validity: "+1d:+2d")
        let start = try #require(try SSHCertificate.read(atPath: path).validFrom)
        let early = await failure(config(key: key, certificates: [path]))
        #expect(early.contains("not valid before \(SSHCertificate.text(for: start))"))
        // The limits themselves: valid from the first, no longer at the last.
        let certificate = try SSHCertificate.read(atPath: path)
        #expect(certificate.problem(at: start) == nil)
        let last = try #require(certificate.validUntil)
        #expect(certificate.problem(at: last) == .expired(last))
    }

    @Test func aFileThatCannotGoWithTheKeyIsNamed() async throws {
        let files = try SSHTestCertificates()
        let key = try files.makeKey("me")
        let other = try files.makeKey("other")
        let hosts = try files.sign("me", isForHosts: true)
        #expect(await failure(config(key: key, certificates: [hosts])).contains("certificate of a server"))
        let otherCertificate = try files.sign("other")
        #expect(await failure(config(key: key, certificates: [otherCertificate])).contains("another private key"))
        for wrong in [key, other + ".pub"] {
            let message = await failure(config(key: key, certificates: [wrong]))
            #expect(message.contains("\(wrong) is not an OpenSSH certificate"))
        }
        let gone = files.path("gone-cert.pub")
        #expect(await failure(config(key: key, certificates: [gone])).contains("\(gone) is not there"))
        // A password does not take its place.
        let password = config(key: nil, certificates: [otherCertificate], password: "typed")
        #expect(await failure(password).contains("needs the private key"))
    }

    @Test func eachSignInReadsTheFileAgain() async throws {
        let files = try SSHTestCertificates()
        let key = try files.makeKey("me")
        let ssh = config(key: key, certificates: [try files.sign("me", identity: "monday")])
        #expect(try await certificate(for: ssh).identity == "monday")
        try files.sign("me", identity: "tuesday")
        #expect(try await certificate(for: ssh).identity == "tuesday")
    }

    /// As ssh does with several `CertificateFile` lines.
    @Test func ofSeveralTheOneOfTheKeyIsUsed() async throws {
        let files = try SSHTestCertificates()
        let key = try files.makeKey("me")
        try files.makeKey("other")
        let paths = [try files.sign("other", identity: "other"), try files.sign("me", identity: "mine")]
        #expect(try await certificate(for: config(key: key, certificates: paths)).identity == "mine")
    }

    /// It never makes the plain key, or another certificate, look alike.
    @Test func theCertificateIsPartOfWhatConnectionsShare() {
        let knownHosts = makeIsolatedKnownHosts()
        func key(_ paths: [String]) -> SSHRouteRegistry.Key {
            SSHRouteRegistry.Key(config(key: "/keys/me", certificates: paths), knownHosts: knownHosts)
        }
        #expect(key(["/keys/a"]) == key(["/keys/a"]))
        #expect(key(["/keys/a"]) != key(["/keys/b"]))
        #expect(key(["/keys/a"]) != key([]))
    }

    @Test func theConfigFileNamesTheCertificate() throws {
        let fixture = try SSHConfigFixture(
            """
            Host named
                IdentityFile ~/.ssh/work
                CertificateFile ~/.ssh/gone.pub
                CertificateFile ~/.ssh/%n.pub
            Host missing
                IdentityFile ~/.ssh/work
                CertificateFile ~/.ssh/gone.pub
            Host usual
                IdentityFile ~/.ssh/work
            Host none
                IdentityFile ~/.ssh/work
                CertificateFile none
            Host behind
                IdentityFile ~/.ssh/other
                ProxyJump usual
            """)
        defer { fixture.remove() }
        for name in ["work", "other", "work-cert.pub", "named.pub"] { try fixture.write("key", to: name) }
        func path(_ name: String) -> String { fixture.folder.appendingPathComponent(name).path }
        #expect(try fixture.route("named").server.certificatePaths == [path("named.pub")])
        #expect(try fixture.route("named").unused.isEmpty)
        // The first one, so that the error can name it.
        #expect(try fixture.route("missing").server.certificatePaths == [path("gone.pub")])
        #expect(try fixture.route("usual").server.certificatePaths == [path("work-cert.pub")])
        #expect(try fixture.route("none").server.certificatePaths.isEmpty)

        func resolved(_ name: String, key: String? = nil, certificates: [String] = []) throws -> SSHConfig {
            try fixture.files().resolved(SSHConfig(
                host: "", port: 0, username: "", privateKeyPath: key, configHost: name, certificatePaths: certificates))
        }
        #expect(try resolved("usual").certificatePaths == [path("work-cert.pub")])
        #expect(try resolved("usual", certificates: ["/keys/own.pub"]).certificatePaths == ["/keys/own.pub"])
        // The file's certificate does not go with a key of one's own.
        #expect(try resolved("usual", key: "/keys/own").certificatePaths.isEmpty)
        // The same key through a link is still the file's key.
        try FileManager.default.createSymbolicLink(atPath: path("link"), withDestinationPath: path("work"))
        #expect(try resolved("usual", key: path("link")).certificatePaths == [path("work-cert.pub")])
        let behind = try resolved("behind")
        #expect(behind.certificatePaths.isEmpty)
        #expect(behind.jumpHosts.map(\.certificatePaths) == [[path("work-cert.pub")]])
    }
}

/// The system SSH engine with certificates: the real ssh, and an sshd that
/// accepts whatever its authority signed and no key.
@Suite("System SSH engine with certificates", .serialized)
struct SystemSSHCertificateTests {
    private func makeServer(trusting files: SSHTestCertificates) throws -> LocalSSHServer {
        // The first value of a setting counts, so the keys of the test server
        // are taken away in a Match block.
        try LocalSSHServer(
            extraConfig: "TrustedUserCAKeys \(files.authority)\nMatch all\n  AuthorizedKeysFile none")
    }

    private func credential(key: String, certificate: String?) async throws -> SSHCredential {
        try await SSHTunnel.credential(for: SSHConfig(
            host: "127.0.0.1", port: 22, username: NSUserName(), privateKeyPath: key,
            certificatePaths: certificate.map { [$0] } ?? []))
    }

    private func open(
        _ server: LocalSSHServer, _ credential: SSHCredential, through jumps: [SSHHop] = [],
        knownHosts: KnownHostsStore
    ) async throws -> SSHTunnel {
        let log = server.directory.appendingPathComponent("ssh-processes-\(UUID().uuidString)")
        let engine = SystemSSHEngine(
            supervisor: SystemSSHEngineTests.supervisor, processLog: SystemSSHProcessLog(fileURL: log),
            readinessTimeout: .seconds(240))
        return try await SSHTunnel.open(
            jumps: jumps, hop: try server.hop(credential: credential, knownHosts: knownHosts),
            targetHost: "127.0.0.1", targetPort: server.port, engine: engine)
    }

    private func refusal(_ body: () async throws -> SSHTunnel) async -> String {
        do {
            await (try await body()).close()
            return ""
        } catch {
            return SSHUnreachable.reason(of: error).localizedDescription
        }
    }

    @Test(arguments: ["ed25519", "ecdsa-256", "ecdsa-384", "ecdsa-521", "rsa-2048"])
    func aServerThatTakesOnlyCertificatesIsSignedInTo(type: String) async throws {
        let files = try SSHTestCertificates()
        let server = try makeServer(trusting: files)
        let knownHosts = makeIsolatedKnownHosts()
        let key = try files.makeKey("me", type: type)
        let plain = try await credential(key: key, certificate: nil)
        let plainKey = try #require(plain.systemIdentity)
        let refused = await refusal { try await open(server, .identity(plainKey), knownHosts: knownHosts) }
        #expect(refused.contains("Permission denied"))

        let signed = try await credential(key: key, certificate: try files.sign("me", identity: "ann"))
        let tunnel = try await open(server, signed, knownHosts: knownHosts)
        #expect(try await readGreeting(port: tunnel.localPort).hasPrefix("SSH-2.0-OpenSSH"))
        #expect(tunnel.certificates.map(\.server) == ["127.0.0.1:\(server.port)"])
        #expect(tunnel.certificates.map(\.certificate.identity) == ["ann"])
        await tunnel.close()
    }

    @Test func aJumpHostAndTheHostBehindItEachGetTheirCertificate() async throws {
        let files = try SSHTestCertificates()
        let edge = try makeServer(trusting: files)
        let inner = try makeServer(trusting: files)
        let knownHosts = makeIsolatedKnownHosts()
        let edgeKey = try files.makeKey("edge")
        let innerKey = try files.makeKey("inner", type: "ecdsa-256")
        let toEdge = try await credential(key: edgeKey, certificate: try files.sign("edge", identity: "edge"))
        let toInner = try await credential(key: innerKey, certificate: try files.sign("inner", identity: "inner"))
        let jump = try edge.hop(credential: toEdge, knownHosts: knownHosts)
        let tunnel = try await open(inner, toInner, through: [jump], knownHosts: knownHosts)
        #expect(try await readGreeting(port: tunnel.localPort).hasPrefix("SSH-2.0-OpenSSH"))
        #expect(tunnel.certificates.map(\.certificate.identity) == ["edge", "inner"])
        await tunnel.close()
    }

    /// The server would accept the key, which ssh tries after the
    /// certificate. The agent signs only for the certificate.
    @Test func thePlainKeyIsNotSignedInWithInstead() async throws {
        let files = try SSHTestCertificates()
        let key = try files.makeKey("me")
        let server = try LocalSSHServer(
            extraConfig: "Match all\n  AuthorizedKeysFile \(files.path("me.pub"))")
        let knownHosts = makeIsolatedKnownHosts()
        let certificate = try files.sign("me", identity: "ann", userNames: ["someone"])
        let signed = try await credential(key: key, certificate: certificate)
        let refused = await refusal { try await open(server, signed, knownHosts: knownHosts) }
        #expect(refused.contains("did not accept the certificate ann"))
        #expect(refused.contains("someone"))

        let plain = try await credential(key: key, certificate: nil)
        let plainKey = try #require(plain.systemIdentity)
        let tunnel = try await open(server, .identity(plainKey), knownHosts: knownHosts)
        #expect(tunnel.isConnected)
        #expect(tunnel.certificates.isEmpty)
        await tunnel.close()
    }
}
