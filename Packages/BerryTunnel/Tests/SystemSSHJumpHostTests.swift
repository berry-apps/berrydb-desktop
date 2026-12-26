import BerryDriverKit
import BerrySSHSupervisorCore
import Foundation
import Testing

@testable import BerryTunnel

/// The system SSH engine through a jump host: two sshd of this Mac, the
/// first of which ssh reaches the second through (`ProxyJump`), and a
/// target the second forwards to.
@Suite("System SSH engine through jump hosts", .serialized)
struct SystemSSHJumpHostTests {
    private func engine(_ log: SystemSSHProcessLog) -> SystemSSHEngine {
        SystemSSHEngine(supervisor: SystemSSHEngineTests.supervisor, processLog: log, readinessTimeout: .seconds(240))
    }

    private func log(_ server: LocalSSHServer) -> SystemSSHProcessLog {
        SystemSSHProcessLog(fileURL: server.directory.appendingPathComponent("ssh-processes-\(UUID().uuidString)"))
    }

    private func key(_ type: String) throws -> SSHCredential {
        guard case .decoded(let key) = try SSHPrivateKey.prepare(
            fileContents: try OpenSSHKeyFixtures.unencrypted(type), passphrase: nil)
        else { throw SSHKeyError.malformed }
        return .privateKey(key)
    }

    private func open(
        jump: LocalSSHServer, host: LocalSSHServer, target: Int, knownHosts: KnownHostsStore,
        jumpCredential: SSHCredential? = nil, hostCredential: SSHCredential? = nil
    ) async throws -> SSHTunnel {
        try await SSHTunnel.open(
            jumps: [try jump.hop(credential: jumpCredential, knownHosts: knownHosts)],
            hop: try host.hop(credential: hostCredential, knownHosts: knownHosts), targetHost: "127.0.0.1",
            targetPort: target, engine: engine(log(jump)))
    }

    private func failure(_ body: () async throws -> Void) async -> (any Error)? {
        do {
            try await body()
            return nil
        } catch {
            return SSHUnreachable.reason(of: error)
        }
    }

    private func children(of parent: pid_t) -> [ProcessIdentity] { childProcesses(of: parent) }

    @Test func theTargetIsReachedThroughTheJumpHostAndEachHostKeyIsRecorded() async throws {
        let jump = try LocalSSHServer()
        let host = try LocalSSHServer()
        let target = try CountingTarget()
        let store = makeIsolatedKnownHosts()

        let tunnel = try await open(jump: jump, host: host, target: target.port, knownHosts: store)
        #expect(try await readGreeting(port: tunnel.localPort) == "target")
        await tunnel.close()
        #expect(store.storedFingerprint(host: "127.0.0.1", port: jump.port) == jump.hostKeyFingerprint)
        #expect(store.storedFingerprint(host: "127.0.0.1", port: host.port) == host.hostKeyFingerprint)

        // Both keys now pinned, ssh checks each strictly without asking.
        let again = try await open(jump: jump, host: host, target: target.port, knownHosts: store)
        #expect(try await readGreeting(port: again.localPort) == "target")
        await again.close()
        #expect(target.connections == 2)
    }

    /// The system ssh names each new server in turn too, sends none of them
    /// a sign-in before that, and leaves the store alone.
    @Test func eachNewServerOfARouteIsAskedAboutInTurn() async throws {
        let jump = try LocalSSHServer()
        let host = try LocalSSHServer()
        let store = makeIsolatedKnownHosts()
        let hops = try [jump, host].map { try $0.hop(knownHosts: makeIsolatedKnownHosts()) }.map { hop in
            SSHHop(host: hop.host, port: hop.port, username: hop.username, credential: hop.credential,
                   knownHosts: store, keepAlive: hop.keepAlive)
        }
        let ssh = engine(log(jump)), target = SSHForwardTarget(host: "127.0.0.1", port: host.port)
        for server in [jump, host] {
            let error = await failure {
                try await ssh.connect(through: [hops[0]], to: hops[1], forwardingTo: target).close()
            }
            guard case DriverError.sshHostKeyUnknown(_, let port, let keyType, let fingerprint, _)? = error as? DriverError
            else {
                Issue.record("got \(String(describing: error))")
                return
            }
            #expect(port == server.port && keyType == "RSA" && fingerprint == server.hostKeyFingerprint)
            #expect(store.storedFingerprint(host: "127.0.0.1", port: server.port) == nil)
            store.trust(host: "127.0.0.1", port: port, fingerprint: fingerprint)
        }
        let transport = try await ssh.connect(through: [hops[0]], to: hops[1], forwardingTo: target)
        for _ in 0..<7_500 where transport.algorithms.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(transport.algorithms.map(\.server) == hops.map { "\($0.host):\($0.port)" })
        #expect(transport.algorithms.allSatisfy { $0.hostKeyType.hasPrefix("rsa-sha2-") && !$0.keyExchange.isEmpty })
        await transport.close()
    }

    private func descendants(of root: pid_t) -> [ProcessIdentity] { descendantProcesses(of: root) }

    private func openThrough(
        _ jumps: [LocalSSHServer], to host: LocalSSHServer, target: Int, knownHosts: KnownHostsStore,
        processLog: SystemSSHProcessLog
    ) async throws -> SSHTunnel {
        try await SSHTunnel.open(
            jumps: try jumps.map { try $0.hop(knownHosts: knownHosts) },
            hop: try host.hop(knownHosts: knownHosts), targetHost: "127.0.0.1", targetPort: target,
            engine: engine(processLog))
    }

    /// With two jump hosts, the ssh that `ProxyJump` starts for the second
    /// one starts another itself for the first, from the same `-F` file
    /// and with the same askpass program. The whole tree signs in, records
    /// each server's key under its own host and port, and ends on close.
    @Test func twoJumpHostsReachTheTargetAndTheWholeProcessTreeEndsOnClose() async throws {
        let first = try LocalSSHServer()
        let second = try LocalSSHServer()
        let host = try LocalSSHServer()
        let target = try CountingTarget()
        let store = makeIsolatedKnownHosts()
        let processLog = log(first)

        let tunnel = try await openThrough(
            [first, second], to: host, target: target.port, knownHosts: store, processLog: processLog)
        #expect(try await readGreeting(port: tunnel.localPort) == "target")
        for server in [first, second, host] {
            #expect(store.storedFingerprint(host: "127.0.0.1", port: server.port) == server.hostKeyFingerprint)
        }
        let supervisor = try #require(
            processLog.entries().map(\.process).first { $0.path.hasSuffix("/berrydb-ssh-supervisor") })
        let tree = descendants(of: supervisor.pid)
        #expect(tree.filter { $0.path.hasSuffix("/ssh") }.count == 3)

        await tunnel.close()
        for _ in 0..<7_500 where tree.contains(where: \.isRunning) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(tree.filter(\.isRunning).isEmpty)

        // Every key now pinned, the nested ssh check each without asking.
        let again = try await openThrough(
            [first, second], to: host, target: target.port, knownHosts: store, processLog: log(first))
        #expect(try await readGreeting(port: again.localPort) == "target")
        await again.close()
        #expect(target.connections == 2)
    }

    /// The second jump host is reached by the ssh that the first nested
    /// ssh carries; its changed key is still reported for it.
    @Test(arguments: [false, true])
    func aChangedKeyOnTheMiddleServerOfThreeIsReportedForIt(fingerprintOnly: Bool) async throws {
        let first = try LocalSSHServer()
        let second = try LocalSSHServer()
        let host = try LocalSSHServer()
        let store = makeIsolatedKnownHosts()
        let other = SSHHostPublicKey(wireBlob: Data(SSHWire.string(Array("ssh-ed25519".utf8))
            + SSHWire.string([UInt8](repeating: 9, count: 32))))!
        if fingerprintOnly {
            store.record(host: "127.0.0.1", port: second.port, fingerprint: other.fingerprint)
        } else {
            store.record(host: "127.0.0.1", port: second.port, key: other)
        }

        let error = await failure {
            _ = try await openThrough(
                [first, second], to: host, target: host.port, knownHosts: store, processLog: log(first))
        }
        guard case DriverError.sshHostKeyChanged(_, let port, let stored, let presented)? = error as? DriverError
        else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(port == second.port)
        #expect(stored == other.fingerprint && presented == second.hostKeyFingerprint)
        #expect(store.storedFingerprint(host: "127.0.0.1", port: second.port) == other.fingerprint)
    }

    /// The jump host refuses to forward anywhere, so the only way to the
    /// SSH host is the route's own, and its failure names the jump host.
    @Test func aJumpHostThatCannotReachTheNextServerIsNamed() async throws {
        let jump = try LocalSSHServer(extraConfig: "PermitOpen none")
        let host = try LocalSSHServer()
        let error = await failure {
            _ = try await open(jump: jump, host: host, target: host.port, knownHosts: makeIsolatedKnownHosts())
        }
        guard case DriverError.connectionFailed(let message)? = error as? DriverError else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(message == "SSH, jump host 1 (127.0.0.1:\(jump.port)): could not open a connection to "
            + "SSH host (127.0.0.1:\(host.port))")
    }

    /// Of two jump hosts, the one that refuses to forward is named: every
    /// server's ssh marks that it signed in, and the askpass program
    /// reports each server ssh asked about.
    @Test(arguments: [0, 1])
    func theJumpHostOfTwoThatCannotReachTheNextServerIsNamed(refusing: Int) async throws {
        let first = try LocalSSHServer(extraConfig: refusing == 0 ? "PermitOpen none" : "")
        let second = try LocalSSHServer(extraConfig: refusing == 1 ? "PermitOpen none" : "")
        let host = try LocalSSHServer()
        let error = await failure {
            _ = try await openThrough(
                [first, second], to: host, target: host.port, knownHosts: makeIsolatedKnownHosts(),
                processLog: log(first))
        }
        guard case DriverError.connectionFailed(let message)? = error as? DriverError else {
            Issue.record("got \(String(describing: error))")
            return
        }
        let expected = refusing == 0
            ? "SSH, jump host 1 (127.0.0.1:\(first.port)): could not open a connection to "
                + "jump host 2 (127.0.0.1:\(second.port))"
            : "SSH, jump host 2 (127.0.0.1:\(second.port)): could not open a connection to "
                + "SSH host (127.0.0.1:\(host.port))"
        #expect(message == expected)
    }

    /// With both jump hosts' full keys pinned, ssh checks them without
    /// asking the askpass program; the marks of the servers it signed in
    /// to still name the one that could not forward.
    @Test func aPinnedJumpHostThatCannotForwardIsNamed() async throws {
        let first = try LocalSSHServer()
        let second = try LocalSSHServer(extraConfig: "PermitOpen none")
        let host = try LocalSSHServer()
        let store = makeIsolatedKnownHosts()
        // Pins the full keys of both jump hosts: `first` forwards to
        // `second`, which is the SSH host of this route.
        let pinning = try await openThrough(
            [first], to: second, target: second.port, knownHosts: store, processLog: log(first))
        await pinning.close()
        #expect(store.storedKey(host: "127.0.0.1", port: second.port) != nil)

        let error = await failure {
            _ = try await openThrough(
                [first, second], to: host, target: host.port, knownHosts: store, processLog: log(first))
        }
        guard case DriverError.connectionFailed(let message)? = error as? DriverError else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(message == "SSH, jump host 2 (127.0.0.1:\(second.port)): could not open a connection to "
            + "SSH host (127.0.0.1:\(host.port))")
    }

    /// Each server keeps its own pin: a changed key on one is reported for
    /// that server, by its host and port, whether its full key or only its
    /// fingerprint is pinned.
    @Test(arguments: [(0, false), (1, false), (0, true), (1, true)])
    func aChangedKeyIsReportedForTheServerThatPresentedIt(index: Int, fingerprintOnly: Bool) async throws {
        let jump = try LocalSSHServer()
        let host = try LocalSSHServer()
        let changed = index == 0 ? jump : host
        let store = makeIsolatedKnownHosts()
        let other = SSHHostPublicKey(wireBlob: Data(SSHWire.string(Array("ssh-ed25519".utf8))
            + SSHWire.string([UInt8](repeating: 9, count: 32))))!
        if fingerprintOnly {
            store.record(host: "127.0.0.1", port: changed.port, fingerprint: other.fingerprint)
        } else {
            store.record(host: "127.0.0.1", port: changed.port, key: other)
        }

        let error = await failure {
            _ = try await open(jump: jump, host: host, target: host.port, knownHosts: store)
        }
        guard case DriverError.sshHostKeyChanged(_, let port, let stored, let presented)? = error as? DriverError
        else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(port == changed.port)
        #expect(stored == other.fingerprint && presented == changed.hostKeyFingerprint)
        #expect(store.storedFingerprint(host: "127.0.0.1", port: changed.port) == other.fingerprint)
    }

    @Test func eachServerSignsInWithItsOwnKey() async throws {
        let jump = try LocalSSHServer()
        let host = try LocalSSHServer()
        let tunnel = try await open(
            jump: jump, host: host, target: host.port, knownHosts: makeIsolatedKnownHosts(),
            jumpCredential: try key("ed25519"), hostCredential: try key("rsa"))
        #expect(try await readGreeting(port: tunnel.localPort).hasPrefix("SSH-2.0-OpenSSH"))
        await tunnel.close()
    }

    /// A password would reach ssh only through another process, so a jump
    /// host that signs in with one is refused, by name, before any starts.
    @Test func aJumpHostWithAPasswordIsRefusedBeforeAnyProcessStarts() async throws {
        let jump = try LocalSSHServer()
        let host = try LocalSSHServer()
        let processLog = log(jump)
        let error = await failure {
            _ = try await SSHTunnel.open(
                jumps: [try jump.hop(credential: .password("secret"), knownHosts: makeIsolatedKnownHosts())],
                hop: try host.hop(knownHosts: makeIsolatedKnownHosts()), targetHost: "127.0.0.1",
                targetPort: host.port, engine: engine(processLog))
        }
        guard case DriverError.connectionFailed(let message)? = error as? DriverError else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(message == "SSH, jump host 1 (127.0.0.1:\(jump.port)): the system ssh engine signs in with a "
            + "private key only")
        #expect(!FileManager.default.fileExists(atPath: processLog.fileURL.path))
    }

    @Test func aZoneBehindAJumpHostIsRefusedBeforeAnyProcessStarts() async throws {
        let jump = try LocalSSHServer()
        let processLog = log(jump)
        let knownHosts = makeIsolatedKnownHosts()
        let error = await failure {
            _ = try await engine(processLog).connect(
                through: [try jump.hop(knownHosts: knownHosts)],
                to: SSHHop(host: "fe80::1%en0", port: 22, username: NSUserName(),
                           credential: try LocalSSHServer.fixtureRSAKey(), knownHosts: knownHosts),
                forwardingTo: SSHForwardTarget(host: "127.0.0.1", port: jump.port))
        }
        guard case DriverError.connectionFailed(let message)? = error as? DriverError else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(message == "SSH, SSH host (fe80::1%en0:22): the interface zone %en0 means something only on "
            + "this Mac, and jump host 1 (127.0.0.1:\(jump.port)) connects to this address; remove the zone")
        #expect(!FileManager.default.fileExists(atPath: processLog.fileURL.path))
    }

    @Test func aRouteLongerThanTheSupervisorTakesIsRefusedBeforeAnyProcessStarts() async throws {
        let server = try LocalSSHServer()
        let processLog = log(server)
        let knownHosts = makeIsolatedKnownHosts()
        let jumps = try (0..<SupervisorOptions.maximumAgentSockets).map { _ in try server.hop(knownHosts: knownHosts) }
        let error = await failure {
            _ = try await engine(processLog).connect(
                through: jumps, to: try server.hop(knownHosts: knownHosts),
                forwardingTo: SSHForwardTarget(host: "127.0.0.1", port: server.port))
        }
        guard case DriverError.connectionFailed(let message)? = error as? DriverError else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(message == "SSH: the system ssh engine connects through at most 15 jump hosts")
        #expect(!FileManager.default.fileExists(atPath: processLog.fileURL.path))
    }

    /// ssh starts the jump host's ssh itself, so the supervisor does not
    /// report it; it must end with the ssh that started it.
    @Test func closingEndsTheSSHOfTheJumpHostToo() async throws {
        let jump = try LocalSSHServer()
        let host = try LocalSSHServer()
        let processLog = log(jump)
        let tunnel = try await SSHTunnel.open(
            jumps: [try jump.hop(knownHosts: makeIsolatedKnownHosts())],
            hop: try host.hop(knownHosts: makeIsolatedKnownHosts()), targetHost: "127.0.0.1",
            targetPort: host.port, engine: engine(processLog))
        let ssh = try #require(processLog.entries().map(\.process).first { $0.path.hasSuffix("/ssh") })
        let proxies = children(of: ssh.pid)
        #expect(proxies.map { ($0.path as NSString).lastPathComponent } == ["ssh"])

        await tunnel.close()
        for _ in 0..<7_500 where proxies.contains(where: \.isRunning) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(proxies.allSatisfy { !$0.isRunning })
    }

    /// The supervisor killed outright cannot end ssh's children. The jump
    /// host's ssh is in the process group of the supervisor's children,
    /// which the kernel hangs up when the supervisor's exit orphans it.
    @Test func aKilledSupervisorLeavesNoSSHOfTheJumpHostBehind() async throws {
        let jump = try LocalSSHServer()
        let host = try LocalSSHServer()
        let processLog = log(jump)
        let tunnel = try await SSHTunnel.open(
            jumps: [try jump.hop(knownHosts: makeIsolatedKnownHosts())],
            hop: try host.hop(knownHosts: makeIsolatedKnownHosts()), targetHost: "127.0.0.1",
            targetPort: host.port, engine: engine(processLog))
        let processes = processLog.entries().map(\.process)
        let ssh = try #require(processes.first { $0.path.hasSuffix("/ssh") })
        let supervisor = try #require(processes.first { $0.path.hasSuffix("/berrydb-ssh-supervisor") })
        let proxies = children(of: ssh.pid)
        #expect(proxies.count == 1)
        #expect(proxies.allSatisfy { getpgid($0.pid) == getpgid(ssh.pid) })

        kill(supervisor.pid, SIGKILL)
        for _ in 0..<7_500 where proxies.contains(where: \.isRunning) || tunnel.transport.isConnected {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(proxies.allSatisfy { !$0.isRunning })
        await tunnel.close()
    }
}
