import BerryDriverKit
import Foundation
import Testing

@testable import BerryTunnel

/// The system SSH engine against sshd of this Mac restricted to outdated
/// algorithms that the ssh of this Mac supports but does not offer by
/// default (OpenSSH 10.6p1 on both sides).
@Suite("System SSH engine with outdated algorithms", .serialized)
struct SystemSSHLegacyAlgorithmTests {
    /// SHA-1 key exchange and `ssh-rsa` host key signatures only.
    static let oldKexAndHostKey = """
        KexAlgorithms diffie-hellman-group14-sha1
        HostKeyAlgorithms ssh-rsa
        """

    private func engine(_ server: LocalSSHServer) -> SystemSSHEngine {
        SystemSSHEngine(
            supervisor: SystemSSHEngineTests.supervisor,
            processLog: SystemSSHProcessLog(
                fileURL: server.directory.appendingPathComponent("ssh-processes-\(UUID().uuidString)")),
            readinessTimeout: .seconds(240), signInDiagnoses: SSHSignInDiagnoses())
    }

    private func failure(_ body: () async throws -> Void) async -> (any Error)? {
        do {
            try await body()
            return nil
        } catch {
            return SSHUnreachable.reason(of: error)
        }
    }

    /// The algorithms a connect asked about for the server at `port`, nil
    /// when it connected or failed for another reason (recorded as an issue).
    private func question(port: Int, _ body: () async throws -> Void) async -> [String]? {
        let error = await failure(body)
        guard case DriverError.sshLegacyAlgorithmsRequired(let host, let asked, let algorithms)? = error,
              host == "127.0.0.1", asked == port
        else {
            Issue.record("expected a question about port \(port), got \(String(describing: error))")
            return nil
        }
        return algorithms
    }

    private func open(
        _ jumps: [LocalSSHServer] = [], to server: LocalSSHServer, target: CountingTarget, store: KnownHostsStore,
        engine: (any SSHTransportEngine)? = nil
    ) async throws {
        let tunnel = try await SSHTunnel.open(
            jumps: try jumps.map { try $0.hop(knownHosts: store) }, hop: try server.hop(knownHosts: store),
            targetHost: "127.0.0.1", targetPort: target.port, engine: engine ?? self.engine(jumps.first ?? server))
        do {
            #expect(try await readGreeting(port: tunnel.localPort) == "target")
            await tunnel.close()
        } catch {
            await tunnel.close()
            throw error
        }
    }

    /// Revoke says that the next connection asks again. It does so while
    /// another one that uses the algorithm is still open.
    @Test func afterRevokeTheNextTunnelAsksAlthoughAConnectionIsOpen() async throws {
        let server = try LocalSSHServer(extraConfig: Self.oldKexAndHostKey)
        let target = try CountingTarget()
        let store = makeIsolatedKnownHosts()
        let (host, port) = ("127.0.0.1", server.port)
        store.allowLegacyAlgorithms(["diffie-hellman-group14-sha1", "ssh-rsa"], host: host, port: port)
        let hop = try server.hop(knownHosts: store)
        let system: any SSHTransportEngine = engine(server)
        let address = SSHForwardTarget(host: host, port: target.port)
        let connect: SSHSharedRoute.Connect = { _ in
            try await system.connect(through: [], to: hop, forwardingTo: address)
        }
        let open: @Sendable () async throws -> SSHSharedRoute = {
            let transport = try await connect(SSHSignInRequest())
            return SSHSharedRoute(
                transport: transport, pins: { [store.storedFingerprint(host: host, port: port)] },
                allowed: { [store.legacyAlgorithms(host: host, port: port)] }, connect: connect)
        }
        let registry = SSHRouteRegistry()
        let key = SSHRouteRegistry.Key(SSHConfig(host: host, port: port, username: hop.username), knownHosts: store)
        let first = try await registry.lease(key, to: address, open: open)
        let second = try await registry.lease(key, to: address, open: open)
        #expect(second.route === first.route)

        store.revokeLegacyAlgorithms(host: host, port: port)
        let asked = await question(port: port) { _ = try await registry.lease(key, to: address, open: open) }
        #expect(asked == ["diffie-hellman-group14-sha1"])
        #expect(first.route.isConnected)
        await first.release()
        await second.release()
    }

    @Test func refusedWithoutConsentAndConnectedAfterIt() async throws {
        let server = try LocalSSHServer(extraConfig: Self.oldKexAndHostKey + "\nCiphers aes128-cbc")
        let target = try CountingTarget()
        let store = makeIsolatedKnownHosts()

        let refused = await failure { try await open(to: server, target: target, store: store) }
        guard case DriverError.sshLegacyAlgorithmsRequired(let host, let port, let algorithms)? = refused else {
            Issue.record("expected the outdated algorithm to be asked about, got \(String(describing: refused))")
            return
        }
        // ssh checks the key exchange first (`kex_choose_conf()` in kex.c
        // of OpenSSH 10.6p1).
        #expect(host == "127.0.0.1" && port == server.port)
        #expect(algorithms == ["diffie-hellman-group14-sha1"])
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: server.port).isEmpty)
        // `hop(knownHosts:)` agreed to the key by its fingerprint. The refused
        // connect added nothing to that.
        #expect(store.storedFingerprint(host: "127.0.0.1", port: server.port) == server.hostKeyFingerprint)
        #expect(store.storedKey(host: "127.0.0.1", port: server.port) == nil)
        #expect(target.connections == 0)

        // Each family the server also needs is its own question, in the
        // order ssh negotiates them; a question leaves the record as it was.
        store.allowLegacyAlgorithms(algorithms, host: host, port: port)
        let hostKey = await question(port: server.port) { try await open(to: server, target: target, store: store) }
        #expect(hostKey == ["ssh-rsa"])
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: server.port) == ["diffie-hellman-group14-sha1"])
        store.allowLegacyAlgorithms(try #require(hostKey), host: host, port: port)
        let cipher = await question(port: server.port) { try await open(to: server, target: target, store: store) }
        #expect(cipher == ["aes128-cbc"])
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: server.port)
            == ["diffie-hellman-group14-sha1", "ssh-rsa"])
        #expect(target.connections == 0)

        store.allowLegacyAlgorithms(try #require(cipher), host: host, port: port)
        try await open(to: server, target: target, store: store)
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: server.port)
            == ["diffie-hellman-group14-sha1", "ssh-rsa", "aes128-cbc"])
        #expect(store.storedFingerprint(host: "127.0.0.1", port: server.port) == server.hostKeyFingerprint)
        #expect(store.storedKey(host: "127.0.0.1", port: server.port)?.algorithm == "ssh-rsa")

        // The pinned RSA key is now checked strictly without asking.
        try await open(to: server, target: target, store: store)
        #expect(target.connections == 2)

        store.revokeLegacyAlgorithms(host: "127.0.0.1", port: server.port)
        let again = await failure { try await open(to: server, target: target, store: store) }
        guard case DriverError.sshLegacyAlgorithmsRequired? = again else {
            Issue.record("expected a revoked consent to ask again, got \(String(describing: again))")
            return
        }
    }

    /// ssh negotiates the algorithms before it sees the host key, so the key
    /// is asked about last. Neither question stores it.
    @Test func aKeyNobodyAgreedToIsNotStored() async throws {
        let server = try LocalSSHServer(extraConfig: Self.oldKexAndHostKey)
        let store = makeIsolatedKnownHosts()
        // The hop of the helper has a store that already trusts the server.
        let trusting = try server.hop(knownHosts: makeIsolatedKnownHosts())
        let hop = SSHHop(
            host: trusting.host, port: trusting.port, username: trusting.username, credential: trusting.credential,
            knownHosts: store, keepAlive: trusting.keepAlive)
        let ssh = engine(server), target = SSHForwardTarget(host: "127.0.0.1", port: server.port)
        for algorithm in ["diffie-hellman-group14-sha1", "ssh-rsa"] {
            let asked = await question(port: server.port) {
                try await ssh.connect(through: [], to: hop, forwardingTo: target).close()
            }
            #expect(asked == [algorithm])
            #expect(store.storedFingerprint(host: "127.0.0.1", port: server.port) == nil)
            store.allowLegacyAlgorithms([algorithm], host: "127.0.0.1", port: server.port)
        }
        let error = await failure { try await ssh.connect(through: [], to: hop, forwardingTo: target).close() }
        guard case DriverError.sshHostKeyUnknown(_, let port, _, let fingerprint, _)? = error else {
            Issue.record("expected a question about the host key, got \(String(describing: error))")
            return
        }
        #expect(port == server.port && fingerprint == server.hostKeyFingerprint)
        #expect(store.storedFingerprint(host: "127.0.0.1", port: server.port) == nil)
    }

    /// A consent covers the algorithm the user saw and nothing more: a
    /// server that later needs an outdated algorithm of another family as
    /// well is asked about again, and the record is left as it was.
    @Test func aNewFamilyAfterAConsentIsAskedAbout() async throws {
        let server = try LocalSSHServer(extraConfig: "KexAlgorithms diffie-hellman-group14-sha1\nCiphers aes128-cbc")
        let target = try CountingTarget()
        let store = makeIsolatedKnownHosts()
        store.allowLegacyAlgorithms(["diffie-hellman-group14-sha1"], host: "127.0.0.1", port: server.port)

        let asked = await question(port: server.port) { try await open(to: server, target: target, store: store) }
        #expect(asked == ["aes128-cbc"])
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: server.port) == ["diffie-hellman-group14-sha1"])
        #expect(target.connections == 0)

        store.allowLegacyAlgorithms(try #require(asked), host: "127.0.0.1", port: server.port)
        try await open(to: server, target: target, store: store)
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: server.port)
            == ["diffie-hellman-group14-sha1", "aes128-cbc"])
        #expect(target.connections == 1)
    }

    /// A consent covers the algorithm the user saw. When the server later
    /// offers only another algorithm of a family already allowed, the user
    /// is asked again and the record is left as it was.
    @Test func anotherAlgorithmOfAnAllowedFamilyIsAskedAbout() async throws {
        let server = try LocalSSHServer(extraConfig: Self.oldKexAndHostKey + "\nCiphers aes128-cbc")
        let target = try CountingTarget()
        let store = makeIsolatedKnownHosts()
        let allowed = ["diffie-hellman-group14-sha1", "ssh-rsa", "aes256-cbc"]
        store.allowLegacyAlgorithms(allowed, host: "127.0.0.1", port: server.port)

        let refused = await failure { try await open(to: server, target: target, store: store) }
        guard case DriverError.sshLegacyAlgorithmsRequired(let host, let port, let algorithms)? = refused else {
            Issue.record("expected the other cipher to be asked about, got \(String(describing: refused))")
            return
        }
        #expect(host == "127.0.0.1" && port == server.port && algorithms == ["aes128-cbc"])
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: server.port) == allowed)
        #expect(target.connections == 0)

        store.allowLegacyAlgorithms(algorithms, host: host, port: port)
        try await open(to: server, target: target, store: store)
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: server.port)
            == ["diffie-hellman-group14-sha1", "ssh-rsa", "aes128-cbc"])
        #expect(target.connections == 1)
    }

    /// A server that now offers only a weaker algorithm of a family already
    /// allowed is asked about again: the allowed one is kept until the user
    /// agrees, so what is allowed stays what the question named.
    @Test(arguments: [
        ("KexAlgorithms diffie-hellman-group1-sha1", "diffie-hellman-group14-sha1", "diffie-hellman-group1-sha1"),
        ("Ciphers 3des-cbc", "aes256-cbc", "3des-cbc"),
    ])
    func aWeakerAlgorithmOfAnAllowedFamilyIsAskedAbout(config: String, allowed: String, offered: String) async throws {
        let server = try LocalSSHServer(extraConfig: config)
        let target = try CountingTarget()
        let store = makeIsolatedKnownHosts()
        store.allowLegacyAlgorithms([allowed], host: "127.0.0.1", port: server.port)

        let refused = await failure { try await open(to: server, target: target, store: store) }
        guard case DriverError.sshLegacyAlgorithmsRequired(let host, let port, let algorithms)? = refused else {
            Issue.record("expected the weaker algorithm to be asked about, got \(String(describing: refused))")
            return
        }
        #expect(host == "127.0.0.1" && port == server.port && algorithms == [offered])
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: server.port) == [allowed])
        #expect(target.connections == 0)

        store.allowLegacyAlgorithms(algorithms, host: host, port: port)
        try await open(to: server, target: target, store: store)
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: server.port) == [offered])
        #expect(target.connections == 1)
    }

    /// Allowing `ssh-rsa` changes nothing about the pin: another RSA key on
    /// the same server is still refused as a changed key.
    @Test func aChangedHostKeyIsStillRefused() async throws {
        let server = try LocalSSHServer(extraConfig: Self.oldKexAndHostKey)
        let target = try CountingTarget()
        let store = makeIsolatedKnownHosts()
        let other = try LocalSSHServer()
        let otherKey = try #require(SSHHostPublicKey(wireBlob: try Data(contentsOf: other.directory
            .appendingPathComponent("host_rsa.pub")).openSSHBlob()))
        store.record(host: "127.0.0.1", port: server.port, key: otherKey)
        store.allowLegacyAlgorithms(["diffie-hellman-group14-sha1", "ssh-rsa"], host: "127.0.0.1", port: server.port)

        let refused = await failure { try await open(to: server, target: target, store: store) }
        guard case DriverError.sshHostKeyChanged(_, let port, let stored, let presented)? = refused else {
            Issue.record("expected a changed host key, got \(String(describing: refused))")
            return
        }
        #expect(port == server.port && stored == other.hostKeyFingerprint && presented == server.hostKeyFingerprint)
        #expect(target.connections == 0)
        #expect(store.storedFingerprint(host: "127.0.0.1", port: server.port) == other.hostKeyFingerprint)
    }

    /// The server behind a jump host needs the outdated algorithms; the jump
    /// host does not, and is left as it is.
    @Test func theServerBehindAJumpHostIsAskedAboutByItsOwnAddress() async throws {
        let jump = try LocalSSHServer()
        let server = try LocalSSHServer(extraConfig: Self.oldKexAndHostKey)
        let target = try CountingTarget()
        let store = makeIsolatedKnownHosts()

        let refused = await failure { try await open([jump], to: server, target: target, store: store) }
        guard case DriverError.sshLegacyAlgorithmsRequired(let host, let port, let algorithms)? = refused else {
            Issue.record("expected the outdated algorithm to be asked about, got \(String(describing: refused))")
            return
        }
        #expect(host == "127.0.0.1" && port == server.port && algorithms == ["diffie-hellman-group14-sha1"])

        store.allowLegacyAlgorithms(algorithms, host: host, port: port)
        let hostKey = await question(port: server.port) {
            try await open([jump], to: server, target: target, store: store)
        }
        #expect(hostKey == ["ssh-rsa"])
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: server.port) == ["diffie-hellman-group14-sha1"])
        store.allowLegacyAlgorithms(try #require(hostKey), host: host, port: port)
        try await open([jump], to: server, target: target, store: store)
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: jump.port).isEmpty)
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: server.port)
            == ["diffie-hellman-group14-sha1", "ssh-rsa"])
        #expect(target.connections == 1)
    }

    @Test func aJumpHostThatNeedsThemIsAskedAbout() async throws {
        let jump = try LocalSSHServer(extraConfig: Self.oldKexAndHostKey)
        let server = try LocalSSHServer()
        let target = try CountingTarget()
        let store = makeIsolatedKnownHosts()

        let refused = await failure { try await open([jump], to: server, target: target, store: store) }
        guard case DriverError.sshLegacyAlgorithmsRequired(let host, let port, _)? = refused else {
            Issue.record("expected the outdated algorithm to be asked about, got \(String(describing: refused))")
            return
        }
        #expect(host == "127.0.0.1" && port == jump.port)

        store.allowLegacyAlgorithms(["diffie-hellman-group14-sha1"], host: host, port: port)
        let hostKey = await question(port: jump.port) {
            try await open([jump], to: server, target: target, store: store)
        }
        #expect(hostKey == ["ssh-rsa"])
        store.allowLegacyAlgorithms(try #require(hostKey), host: host, port: port)
        try await open([jump], to: server, target: target, store: store)
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: jump.port)
            == ["diffie-hellman-group14-sha1", "ssh-rsa"])
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: server.port).isEmpty)
        #expect(target.connections == 1)
    }

    /// Accepts only SHA-1 `ssh-rsa` signatures, as a server older than
    /// OpenSSH 7.2 does. This sshd lists only `ssh-rsa` in `server-sig-algs`
    /// (observed with `ssh -v` of OpenSSH 10.6p1), where such a server sends
    /// none; with either, ssh signs with an RSA key only when `ssh-rsa` is
    /// in its `PubkeyAcceptedAlgorithms`.
    static let sha1SignaturesOnly = "PubkeyAcceptedAlgorithms ssh-rsa"
    static let sha1SignIn = "ssh-rsa sign-in"

    @Test func anRSAKeyAsksBeforeSigningInWithSHA1AndAsksAgainAfterARevoke() async throws {
        let server = try LocalSSHServer(extraConfig: Self.sha1SignaturesOnly)
        let target = try CountingTarget()
        let store = makeIsolatedKnownHosts()

        let asked = await question(port: server.port) { try await open(to: server, target: target, store: store) }
        #expect(asked == [Self.sha1SignIn])
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: server.port).isEmpty)
        #expect(target.connections == 0)

        store.allowLegacyAlgorithms(try #require(asked), host: "127.0.0.1", port: server.port)
        try await open(to: server, target: target, store: store)
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: server.port) == [Self.sha1SignIn])
        #expect(target.connections == 1)

        store.revokeLegacyAlgorithms(host: "127.0.0.1", port: server.port)
        let again = await question(port: server.port) { try await open(to: server, target: target, store: store) }
        #expect(again == [Self.sha1SignIn])
        #expect(target.connections == 1)
    }

    /// Allowing the `ssh-rsa` host key does not allow SHA-1 sign-in: each
    /// is its own question.
    @Test func anRSAHostKeyConsentDoesNotCoverSHA1SignIn() async throws {
        let server = try LocalSSHServer(extraConfig: "HostKeyAlgorithms ssh-rsa\n" + Self.sha1SignaturesOnly)
        let target = try CountingTarget()
        let store = makeIsolatedKnownHosts()

        let hostKey = await question(port: server.port) { try await open(to: server, target: target, store: store) }
        #expect(hostKey == ["ssh-rsa"])
        store.allowLegacyAlgorithms(try #require(hostKey), host: "127.0.0.1", port: server.port)
        let signIn = await question(port: server.port) { try await open(to: server, target: target, store: store) }
        #expect(signIn == [Self.sha1SignIn])
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: server.port) == ["ssh-rsa"])
        store.allowLegacyAlgorithms(try #require(signIn), host: "127.0.0.1", port: server.port)
        try await open(to: server, target: target, store: store)
        #expect(target.connections == 1)
    }

    @Test func aJumpHostThatAcceptsOnlySHA1SignaturesIsAskedAboutAlone() async throws {
        let jump = try LocalSSHServer(extraConfig: Self.sha1SignaturesOnly)
        let server = try LocalSSHServer()
        let target = try CountingTarget()
        let store = makeIsolatedKnownHosts()

        let asked = await question(port: jump.port) {
            try await open([jump], to: server, target: target, store: store)
        }
        #expect(asked == [Self.sha1SignIn])
        store.allowLegacyAlgorithms(try #require(asked), host: "127.0.0.1", port: jump.port)
        try await open([jump], to: server, target: target, store: store)
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: jump.port) == [Self.sha1SignIn])
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: server.port).isEmpty)
        #expect(target.connections == 1)
    }

    @Test func theServerBehindAJumpHostThatAcceptsOnlySHA1SignaturesIsAskedAboutAlone() async throws {
        let jump = try LocalSSHServer()
        let server = try LocalSSHServer(extraConfig: Self.sha1SignaturesOnly)
        let target = try CountingTarget()
        let store = makeIsolatedKnownHosts()

        let asked = await question(port: server.port) {
            try await open([jump], to: server, target: target, store: store)
        }
        #expect(asked == [Self.sha1SignIn])
        store.allowLegacyAlgorithms(try #require(asked), host: "127.0.0.1", port: server.port)
        try await open([jump], to: server, target: target, store: store)
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: jump.port).isEmpty)
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: server.port) == [Self.sha1SignIn])
        #expect(target.connections == 1)
    }

    /// SHA-1 cannot help a server that accepts no RSA signature at all: the
    /// connect fails with ssh's reason. A key the server does not authorize
    /// is `SystemSSHEngineTests.aKeyTheServerDoesNotAuthorizeFailsWithSSHsReason`.
    @Test func anRSAKeyTheServerAcceptsNoSignatureOfIsNotAskedAbout() async throws {
        let server = try LocalSSHServer(extraConfig: "PubkeyAcceptedAlgorithms ssh-ed25519")
        let store = makeIsolatedKnownHosts()
        let refused = await failure {
            try await open(to: server, target: try CountingTarget(), store: store)
        }
        guard case DriverError.connectionFailed(let message)? = refused else {
            Issue.record("expected ssh's own error, got \(String(describing: refused))")
            return
        }
        #expect(message.hasSuffix("Permission denied (publickey)."), "\(message)")
        #expect(store.legacyAlgorithms(host: "127.0.0.1", port: server.port).isEmpty)
    }

    /// A key of another type never signs with `ssh-rsa`, so a refused
    /// sign-in runs ssh once.
    @Test func aRefusedEd25519KeyRunsSshOnce() async throws {
        let server = try LocalSSHServer(extraConfig: "PubkeyAcceptedAlgorithms rsa-sha2-512")
        guard case .decoded(let key) = try SSHPrivateKey.prepare(
            fileContents: try OpenSSHKeyFixtures.unencrypted("ed25519"), passphrase: nil)
        else { throw SSHKeyError.malformed }
        let steps = ConnectSteps()
        var engine = engine(server)
        engine.steps = steps.record
        let refused = await failure {
            _ = try await engine.connect(
                through: [], to: try server.hop(credential: .privateKey(key), knownHosts: makeIsolatedKnownHosts()),
                forwardingTo: SSHForwardTarget(host: "127.0.0.1", port: server.port))
        }
        guard case DriverError.connectionFailed? = refused else {
            Issue.record("expected ssh's own error, got \(String(describing: refused))")
            return
        }
        #expect(steps.all.filter { $0 == .supervisorStopped }.count == 1)
    }

    /// A server whose refusal of an RSA key a second run showed has nothing
    /// to do with SHA-1 is not run against twice again while the app runs:
    /// each later refused connect costs the server one failed sign-in.
    @Test func aServerFoundToNeedNoSHA1SignInIsNotDiagnosedAgain() async throws {
        let server = try LocalSSHServer(extraConfig: "PubkeyAcceptedAlgorithms ssh-ed25519")
        let hop = try server.hop(knownHosts: makeIsolatedKnownHosts())
        let steps = ConnectSteps()
        var engine = engine(server)
        engine.steps = steps.record
        let runs = { steps.all.filter { $0 == .supervisorStopped }.count }
        for expected in [2, 3, 4] {
            let refused = await failure {
                _ = try await engine.connect(
                    through: [], to: hop, forwardingTo: SSHForwardTarget(host: "127.0.0.1", port: server.port))
            }
            guard case DriverError.connectionFailed(let message)? = refused else {
                Issue.record("expected ssh's own error, got \(String(describing: refused))")
                return
            }
            #expect(message.hasSuffix("Permission denied (publickey)."), "\(message)")
            #expect(runs() == expected)
        }

        // Another engine of the app shares what was found out.
        var again = self.engine(server)
        again.signInDiagnoses = engine.signInDiagnoses
        again.steps = steps.record
        _ = await failure {
            _ = try await again.connect(
                through: [], to: hop, forwardingTo: SSHForwardTarget(host: "127.0.0.1", port: server.port))
        }
        #expect(runs() == 5)
    }

    /// A second run that ends before the server refuses the key shows
    /// nothing about SHA-1, so the next refused connect runs twice again.
    @Test func aDiagnosisThatEndsBeforeTheRefusalIsNotRemembered() async throws {
        let server = try LocalSSHServer(extraConfig: "PubkeyAcceptedAlgorithms ssh-ed25519")
        let other = try LocalSSHServer()
        let store = makeIsolatedKnownHosts()
        store.trust(host: "127.0.0.1", port: server.port, fingerprint: server.hostKeyFingerprint)
        let port = server.port
        let otherFingerprint = other.hostKeyFingerprint
        let steps = ConnectSteps()
        var engine = engine(server)
        engine.steps = { step in
            steps.record(step)
            // The second run meets a pin that is not the server's key.
            if step == .supervisorStopped, steps.all.filter({ $0 == .supervisorStopped }).count == 1 {
                store.repin(host: "127.0.0.1", port: port, fingerprint: otherFingerprint)
            }
        }
        let hop = try server.hop(knownHosts: store)
        _ = await failure {
            _ = try await engine.connect(
                through: [], to: hop, forwardingTo: SSHForwardTarget(host: "127.0.0.1", port: server.port))
        }
        #expect(steps.all.filter { $0 == .supervisorStopped }.count == 2)

        store.repin(host: "127.0.0.1", port: server.port, fingerprint: server.hostKeyFingerprint)
        _ = await failure {
            _ = try await engine.connect(
                through: [], to: hop, forwardingTo: SSHForwardTarget(host: "127.0.0.1", port: server.port))
        }
        #expect(steps.all.filter { $0 == .supervisorStopped }.count == 4)
    }

    /// What is found out about a server holds for the route that reached
    /// it: the same address behind a jump host may be another machine.
    @Test func aServerFoundToNeedNoSHA1SignInIsRememberedForItsRoute() throws {
        let store = makeIsolatedKnownHosts()
        let credential = try LocalSSHServer.fixtureRSAKey()
        func hop(_ host: String, _ port: Int) -> SSHHop {
            SSHHop(host: host, port: port, username: "berry", credential: credential, knownHosts: store, keepAlive: .standard)
        }
        let diagnoses = SSHSignInDiagnoses()
        let edge = hop("edge.example", 22), inner = hop("10.0.0.2", 22)
        diagnoses.recordNoSHA1Need(route: [edge, inner], server: 1)
        #expect(diagnoses.needsNoSHA1(route: [edge, inner], server: 1))
        #expect(diagnoses.needsNoSHA1(route: [edge, inner, hop("db.example", 22)], server: 1))
        #expect(!diagnoses.needsNoSHA1(route: [inner], server: 0))
        #expect(!diagnoses.needsNoSHA1(route: [hop("edge.example", 2222), inner], server: 1))
        #expect(!diagnoses.needsNoSHA1(route: [edge, inner], server: 0))
        #expect(!SSHSignInDiagnoses().needsNoSHA1(route: [edge, inner], server: 1))
    }

    /// A connect cancelled while ssh runs a second time to find out which
    /// algorithm the server failed to negotiate ends as cancelled, not with
    /// the first run's error.
    @Test func aConnectCancelledDuringTheNegotiationDiagnosisEndsCancelled() async throws {
        let server = try LocalSSHServer(extraConfig: Self.oldKexAndHostKey)
        let hop = try server.hop(knownHosts: makeIsolatedKnownHosts())
        let pending = PendingTask()
        var cancelling = engine(server)
        cancelling.steps = { step in
            if step == .supervisorStopped { pending.cancel() }
        }
        let engine = cancelling
        let task = Task {
            _ = try await engine.connect(
                through: [], to: hop, forwardingTo: SSHForwardTarget(host: "127.0.0.1", port: server.port))
        }
        pending.set(task)
        let error = await failure { try await task.value }
        #expect(error is CancellationError, "got \(String(describing: error))")
    }

    /// A connect cancelled while ssh runs a second time to find out why the
    /// RSA key was refused ends as cancelled, not with the first refusal.
    @Test func aConnectCancelledDuringTheSignInDiagnosisEndsCancelled() async throws {
        let server = try LocalSSHServer(extraConfig: "PubkeyAcceptedAlgorithms ssh-ed25519")
        let hop = try server.hop(knownHosts: makeIsolatedKnownHosts())
        let pending = PendingTask()
        var cancelling = engine(server)
        cancelling.steps = { step in
            if step == .supervisorStopped { pending.cancel() }
        }
        let engine = cancelling
        let task = Task {
            _ = try await engine.connect(
                through: [], to: hop, forwardingTo: SSHForwardTarget(host: "127.0.0.1", port: server.port))
        }
        pending.set(task)
        let error = await failure { try await task.value }
        #expect(error is CancellationError, "got \(String(describing: error))")
    }

    /// A host key that changes while ssh runs a second time to find out why
    /// the RSA key was refused is reported as a changed key. The key is
    /// authorized only after the first run, so the second signs in; the
    /// pin changes once it has, before the engine records the key ssh was
    /// shown.
    @Test func aHostKeyChangedDuringTheSignInDiagnosisIsReportedAsSuch() async throws {
        let server = try LocalSSHServer()
        let other = try LocalSSHServer()
        let authorized = server.directory.appendingPathComponent("authorized_keys")
        let keys = try Data(contentsOf: authorized)
        try Data().write(to: authorized)
        let store = makeIsolatedKnownHosts()
        store.trust(host: "127.0.0.1", port: server.port, fingerprint: server.hostKeyFingerprint)
        let port = server.port
        let otherFingerprint = other.hostKeyFingerprint
        var engine = engine(server)
        engine.steps = { step in
            switch step {
            case .supervisorStopped: try? keys.write(to: authorized)
            case .listening: store.repin(host: "127.0.0.1", port: port, fingerprint: otherFingerprint)
            default: break
            }
        }
        let refused = await failure {
            _ = try await engine.connect(
                through: [], to: try server.hop(knownHosts: store),
                forwardingTo: SSHForwardTarget(host: "127.0.0.1", port: server.port))
        }
        guard case DriverError.sshHostKeyChanged(_, let changed, let stored, let presented)? = refused else {
            Issue.record("expected a changed host key, got \(String(describing: refused))")
            return
        }
        #expect(changed == server.port && stored == other.hostKeyFingerprint && presented == server.hostKeyFingerprint)
    }

    /// A key SwiftNIO SSH signs with goes to the system ssh when the server
    /// shares no algorithm with SwiftNIO SSH, and the question comes from
    /// there.
    @Test func theInProcessEngineHandsTheServerToTheSystemSsh() async throws {
        let server = try LocalSSHServer(extraConfig: Self.oldKexAndHostKey)
        let target = try CountingTarget()
        let store = makeIsolatedKnownHosts()
        guard case .decoded(let key) = try SSHPrivateKey.prepare(
            fileContents: try OpenSSHKeyFixtures.unencrypted("ed25519"), passphrase: nil)
        else { throw SSHKeyError.malformed }
        let hop = try server.hop(credential: .privateKey(key), knownHosts: store)
        let engine = AgreeingEngine(NIOSSHEngine(fallback: engine(server)))

        let refused = await failure {
            _ = try await SSHTunnel.open(hop: hop, targetHost: "127.0.0.1", targetPort: target.port, engine: engine)
        }
        guard case DriverError.sshLegacyAlgorithmsRequired(_, let port, _)? = refused else {
            Issue.record("expected the outdated algorithm to be asked about, got \(String(describing: refused))")
            return
        }
        #expect(port == server.port)
    }
}

extension Data {
    /// The key blob of an OpenSSH public key file's contents.
    fileprivate func openSSHBlob() throws -> Data {
        let fields = String(decoding: self, as: UTF8.self).split(separator: " ")
        return try #require(fields.count >= 2 ? Data(base64Encoded: String(fields[1])) : nil)
    }
}

/// A task a connect step can cancel once it has been created.
final class PendingTask: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, any Error>?
    private var cancelled = false

    func set(_ task: Task<Void, any Error>) {
        let cancel = lock.withLock { () -> Bool in
            self.task = task
            return cancelled
        }
        if cancel { task.cancel() }
    }

    func cancel() {
        let task = lock.withLock { () -> Task<Void, any Error>? in
            cancelled = true
            return self.task
        }
        task?.cancel()
    }
}
