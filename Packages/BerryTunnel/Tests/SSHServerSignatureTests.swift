import BerryDriverKit
import BerryDriverTestKit
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOSSH
import Testing

@testable import BerryTunnel

/// Sign-ins of the in-process engine with a signature BerryDB makes: an RSA
/// key, a key of an agent, a certificate.
@Suite("Signatures for the in-process SSH sign-in", .timeLimit(.minutes(2)))
struct SSHServerSignatureTests {
    private typealias Signer = NIOSSHUserAuthenticationOffer.Offer.PublicKeySigner

    private enum Limit: Equatable { case stopped, started }

    private let loop = MultiThreadedEventLoopGroup.singleton.next()

    private func hop(_ credential: SSHCredential) -> SSHHop {
        SSHHop(
            host: "edge", port: 22, username: "ops", credential: credential, knownHosts: makeIsolatedKnownHosts())
    }

    private func signer(for credential: SSHCredential, in signIn: SSHServerSignIn) throws -> Signer {
        guard case .publicKeySigner(let signer) = try NIOSSHEngine.offer(for: credential)(signIn) else {
            throw DriverError.unsupported("not an offer BerryDB signs")
        }
        return signer
    }

    /// The signature over `data`, asked for on the event loop as SwiftNIO SSH
    /// does.
    private func signature(_ signer: Signer, over data: [UInt8]) async throws -> [UInt8] {
        let signed = loop.flatSubmit { [loop] () -> EventLoopFuture<ByteBuffer> in
            let promise = loop.makePromise(of: ByteBuffer.self)
            signer.sign(ByteBuffer(bytes: data), promise)
            return promise.futureResult
        }
        return Array(try await signed.get().readableBytesView)
    }

    /// The offer of `identity` carries `key` under `algorithm`, and its
    /// signature is of `format` and right.
    private func expectOffer(
        _ credential: SSHCredential, algorithm: String, key: [UInt8], format: String
    ) async throws {
        let signIn = SSHServerSignIn(hop(credential))
        try await loop.submit { [loop] in
            signIn.begin(on: loop, startLimit: {}, stopLimit: {}, fail: { _ in })
        }.get()
        let signer = try signer(for: credential, in: signIn)
        #expect(signer.algorithm == algorithm)
        #expect(Array(signer.publicKey.readableBytesView) == key)
        let data = Array("what a sign-in request is signed over".utf8)
        let signature = try await signature(signer, over: data)
        var reader = AgentReader(signature)
        #expect(reader.name() == format)
        let plain = try #require(credential.systemIdentity).publicKeyBlob
        #expect(SSHHostKeySignature.isValid(signature, of: data, by: plain))
    }

    /// RSA signs with SHA-512 under the key type `ssh-rsa` (RFC 8332).
    @Test func anRSAKeySignsWithSHA512() async throws {
        let key = try FakeSSHAgent.fixture("rsa")
        try await expectOffer(
            .privateKey(key), algorithm: "rsa-sha2-512", key: key.publicKeyBlob, format: "rsa-sha2-512")
    }

    @Test(arguments: ["ed25519", "ecdsa-p256", "ecdsa-p384", "ecdsa-p521", "rsa"])
    func aKeyOfAnAgentSigns(type: String) async throws {
        let key = try FakeSSHAgent.fixture(type)
        let fake = try FakeSSHAgent.holding([key])
        let algorithm = type == "rsa" ? "rsa-sha2-512" : key.keyType
        try await expectOffer(
            .identity(try fake.identity()), algorithm: algorithm, key: key.publicKeyBlob, format: algorithm)
    }

    /// The server gets the bytes the authority signed, and a signature in the
    /// format of the plain key (PROTOCOL.certkeys of OpenSSH 10.0p1).
    @Test(arguments: ["ed25519", "ecdsa-256", "rsa-2048"])
    func aCertificateTakesThePlaceOfTheKey(type: String) async throws {
        let files = try SSHTestCertificates()
        let key = try files.makeKey("me", type: type)
        let path = try files.sign("me")
        let certificate = try SSHCertificate.read(atPath: path)
        let credential = try await SSHTunnel.credential(for: SSHConfig(
            host: "edge", username: "ops", privateKeyPath: key, certificatePaths: [path]))
        let identity = try #require(credential.systemIdentity)
        let format = type == "rsa-2048" ? "rsa-sha2-512" : identity.keyType
        try await expectOffer(
            credential, algorithm: format + "-cert-v01@openssh.com", key: certificate.blob, format: format)
    }

    /// The time limit is the server's. It stops while the agent waits for the
    /// person, and runs again for what the server does with the signature.
    @Test func theTimeLimitStopsWhileTheAgentWaits() async throws {
        let key = try FakeSSHAgent.fixture("ed25519")
        let agreed = DispatchSemaphore(value: 0)
        let fake = try FakeSSHAgent { message in
            var reader = AgentReader(message)
            guard reader.byte() == SSHAgentMessage.signRequest else {
                return FakeSSHAgent.identities([(key.publicKeyBlob, "asks")])
            }
            _ = reader.string()
            guard agreed.wait(timeout: .now() + 240) == .success, let data = reader.string(),
                  let signature = try? SSHAgentSigner.signature(of: data, with: key, flags: 0)
            else { return [SSHAgentMessage.failure] }
            return [SSHAgentMessage.signResponse] + SSHWire.string(signature)
        }
        let credential = SSHCredential.identity(try fake.identity())
        let signIn = SSHServerSignIn(hop(credential))
        let limits = NIOLockedValueBox<[Limit]>([])
        try await loop.submit { [loop] in
            signIn.begin(
                on: loop, startLimit: { limits.withLockedValue { $0.append(.started) } },
                stopLimit: {
                    limits.withLockedValue { $0.append(.stopped) }
                    agreed.signal()
                },
                fail: { _ in })
        }.get()
        _ = try await signature(try signer(for: credential, in: signIn), over: [1, 2, 3])
        #expect(limits.withLockedValue { $0 } == [.stopped, .started])
    }

    /// Nobody needs the signature any more once the server has closed the
    /// connection, and the person learns that it waited for the agent.
    @Test func theWaitForTheAgentEndsWithTheSignIn() async throws {
        let key = try FakeSSHAgent.fixture("ed25519")
        let fake = try FakeSSHAgent { message in
            message.first == SSHAgentMessage.requestIdentities
                ? FakeSSHAgent.identities([(key.publicKeyBlob, "asks")]) : nil
        }
        let credential = SSHCredential.identity(try fake.identity())
        let signIn = SSHServerSignIn(hop(credential))
        let reason = NIOLockedValueBox("")
        try await loop.submit { [loop] in
            signIn.begin(
                on: loop, startLimit: {},
                stopLimit: {
                    let error = signIn.reason(for: SignInConnectionClosed())
                    reason.withLockedValue { $0 = error.localizedDescription }
                    signIn.end()
                },
                fail: { _ in })
        }.get()
        let signer = try signer(for: credential, in: signIn)
        await #expect(throws: DriverError.self) { _ = try await signature(signer, over: [1, 2, 3]) }
        #expect(reason.withLockedValue { $0 }.contains("did not answer in time"))
        // A sign-in that is over asks no agent.
        let requests = fake.requests.count
        await #expect(throws: CancellationError.self) { _ = try await signature(signer, over: [1, 2, 3]) }
        #expect(fake.requests.count == requests)
    }

    @Test func anAgentThatRefusesIsNamed() async throws {
        let key = try FakeSSHAgent.fixture("ed25519")
        let fake = try FakeSSHAgent { message in
            message.first == SSHAgentMessage.requestIdentities
                ? FakeSSHAgent.identities([(key.publicKeyBlob, "locked away")]) : [SSHAgentMessage.failure]
        }
        let server = try await LoopbackSSHServer.start()
        let knownHosts = makeIsolatedKnownHosts()
        let hop = SSHHop(
            host: "127.0.0.1", port: server.port, username: LoopbackSSHServer.username,
            credential: .identity(try fake.identity()), knownHosts: knownHosts)
        let target = SSHForwardTarget(host: "db.internal", port: 5432)
        do {
            await (try await AgreeingEngine(NIOSSHEngine()).connect(to: hop, forwardingTo: target)).close()
            Issue.record("signed in without a signature")
        } catch {
            #expect(!(error is SSHUnreachable))
            let message = error.localizedDescription
            #expect(message.contains("no signature with the key locked away"))
            #expect(message.contains("the SSH agent refused"))
        }
        await server.close()
    }

    // MARK: An OpenSSH server

    /// An sshd with an Ed25519 host key next to its RSA one, which SwiftNIO
    /// SSH does not know.
    private func makeServer(_ files: SSHTestCertificates, _ config: String = "") throws -> LocalSSHServer {
        try LocalSSHServer(extraConfig: "HostKey \(try files.makeKey("host"))\n\(config)")
    }

    private func open(_ server: LocalSSHServer, _ credential: SSHCredential) async throws -> SSHTunnel {
        let hop = SSHHop(
            host: "127.0.0.1", port: server.port, username: NSUserName(), credential: credential,
            knownHosts: makeIsolatedKnownHosts())
        return try await SSHTunnel.open(
            hop: hop, targetHost: "127.0.0.1", targetPort: server.port, engine: AgreeingEngine(NIOSSHEngine()))
    }

    @Test func openSSHTakesAnRSAKeyInThisProcess() async throws {
        let files = try SSHTestCertificates()
        let server = try makeServer(files)
        let tunnel = try await open(server, try LocalSSHServer.fixtureRSAKey())
        #expect(try await readGreeting(port: tunnel.localPort).hasPrefix("SSH-2.0-OpenSSH"))
        #expect(tunnel.certificates.isEmpty)
        await tunnel.close()
        // The folder holds the host key of a server that still runs.
        withExtendedLifetime(files) {}
    }

    @Test(arguments: ["ed25519", "ecdsa-256", "rsa-2048"])
    func openSSHTakesACertificateInThisProcess(type: String) async throws {
        let files = try SSHTestCertificates()
        let server = try makeServer(
            files, "TrustedUserCAKeys \(files.authority)\nMatch all\n  AuthorizedKeysFile none")
        let key = try files.makeKey("me", type: type)
        func credential(_ identity: String, for user: String) async throws -> SSHCredential {
            let path = try files.sign("me", identity: identity, userNames: [user])
            return try await SSHTunnel.credential(for: SSHConfig(
                host: "127.0.0.1", username: NSUserName(), privateKeyPath: key, certificatePaths: [path]))
        }
        let tunnel = try await open(server, try await credential("ann", for: NSUserName()))
        #expect(try await readGreeting(port: tunnel.localPort).hasPrefix("SSH-2.0-OpenSSH"))
        #expect(tunnel.certificates.map(\.server) == ["127.0.0.1:\(server.port)"])
        #expect(tunnel.certificates.map(\.certificate.identity) == ["ann"])
        await tunnel.close()

        let other = try await credential("bob", for: "someone")
        do {
            await (try await open(server, other)).close()
            Issue.record("signed in with a certificate for someone else")
        } catch {
            #expect(error.localizedDescription.contains("did not accept the certificate bob"))
        }
    }
}
