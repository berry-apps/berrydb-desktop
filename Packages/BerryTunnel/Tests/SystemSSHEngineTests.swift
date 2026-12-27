import BerryDriverKit
import BerryDriverTestKit
import BerrySSHSupervisorCore
import Foundation
import NIOCore
import Testing

@testable import BerryTunnel

/// An sshd of this Mac (`/usr/sbin/sshd`), run as the current user on a
/// free port of 127.0.0.1 with only an RSA host key, which SwiftNIO SSH
/// cannot use. It authorizes the key fixture of every type.
final class LocalSSHServer: @unchecked Sendable {
    let directory: URL
    let port: Int
    let hostKeyFingerprint: String
    private let process = Process()

    var pid: pid_t { process.processIdentifier }

    /// `extraConfig` is appended to the sshd_config.
    init(extraConfig: String = "") throws {
        directory = URL(fileURLWithPath: "/tmp/bse-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let hostKey = directory.appendingPathComponent("host_rsa").path
        try Self.run("/usr/bin/ssh-keygen", ["-q", "-t", "rsa", "-b", "2048", "-N", "", "-C", "test", "-f", hostKey])
        hostKeyFingerprint = String(
            try Self.run("/usr/bin/ssh-keygen", ["-l", "-E", "sha256", "-f", hostKey + ".pub"])
                .split(separator: " ")[1])
        let authorized = directory.appendingPathComponent("authorized_keys")
        let publicKeys = try OpenSSHKeyFixtures.types.map { try OpenSSHKeyFixtures.file($0, "key.pub") }
        try publicKeys.reduce(Data(), +).write(to: authorized)
        port = try Self.freePort()
        let config = """
            Port \(port)
            ListenAddress 127.0.0.1
            HostKey \(hostKey)
            AuthorizedKeysFile \(authorized.path)
            PasswordAuthentication no
            KbdInteractiveAuthentication no
            UsePAM no
            StrictModes no
            AllowTcpForwarding yes
            PidFile \(directory.appendingPathComponent("sshd.pid").path)
            \(extraConfig)
            """
        let configPath = directory.appendingPathComponent("sshd_config")
        try config.write(to: configPath, atomically: true, encoding: .utf8)
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        process.arguments = ["-D", "-e", "-f", configPath.path]
        // None of this process's standard descriptors: sshd outlives this
        // process should it die, and swift test reads its output until
        // every holder of the pipe has closed it. A CI run hung that way,
        // with four of these sshd holding the pipe and no test process.
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        for _ in 0..<7_500 {
            if (try? readGreetingNow()) != nil { return }
            usleep(20_000)
        }
        throw DriverError.connectionFailed("sshd did not start")
    }

    /// Polls rather than calling `waitUntilExit`, which waits on the run
    /// loop of the calling thread and never returned on a Swift concurrency
    /// thread in these tests.
    deinit {
        process.terminate()
        for _ in 0..<7_500 where process.isRunning { usleep(20_000) }
        try? FileManager.default.removeItem(at: directory)
    }

    /// Trusts this server in `knownHosts` unless something is pinned there.
    func hop(credential: SSHCredential? = nil, knownHosts: KnownHostsStore) throws -> SSHHop {
        if knownHosts.storedFingerprint(host: "127.0.0.1", port: port) == nil {
            knownHosts.trust(host: "127.0.0.1", port: port, fingerprint: hostKeyFingerprint)
        }
        return SSHHop(
            host: "127.0.0.1", port: port, username: NSUserName(),
            credential: try credential ?? Self.fixtureRSAKey(), knownHosts: knownHosts, keepAlive: .standard)
    }

    static func fixtureRSAKey() throws -> SSHCredential {
        guard case .decoded(let key) = try SSHPrivateKey.prepare(
            fileContents: try OpenSSHKeyFixtures.unencrypted("rsa"), passphrase: nil)
        else { throw SSHKeyError.malformed }
        return .privateKey(key)
    }

    private func readGreetingNow() throws -> String {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port)).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw DriverError.notConnected }
        return "up"
    }

    static func freePort() throws -> Int {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    @discardableResult
    static func run(_ path: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return text
    }
}

/// A TCP server on 127.0.0.1 that counts the connections it accepts and
/// greets each with one line.
final class CountingTarget: @unchecked Sendable {
    let port: Int
    private let descriptor: Int32
    private let lock = NSLock()
    private var accepted = 0

    init() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        self.descriptor = descriptor
        // Each accepted socket inherits SO_NOSIGPIPE from the listener, even
        // one whose client has already reset the connection, when setting
        // it on the accepted socket fails with EINVAL (both observed on
        // macOS 27.3). The greeting to a client that left then fails with
        // EPIPE instead of raising SIGPIPE in the test process.
        var on: Int32 = 1
        guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw DriverError.connectionFailed("target could not set SO_NOSIGPIPE")
        }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard bound, listen(descriptor, 8) == 0 else { throw DriverError.connectionFailed("target did not listen") }
        port = Int(UInt16(bigEndian: address.sin_port))
        let thread = Thread { [self] in
            while true {
                let client = accept(descriptor, nil, nil)
                guard client >= 0 else { return }
                lock.withLock { accepted += 1 }
                _ = "target\n".withCString { write(client, $0, 7) }
                close(client)
            }
        }
        thread.start()
    }

    var connections: Int { lock.withLock { accepted } }

    deinit {
        shutdown(descriptor, SHUT_RDWR)
        close(descriptor)
    }
}

/// The supervisor started under a shell that stands in for the app, so a
/// test can kill the parent, with the agent served by this process on the
/// socket the shell passes on as descriptor 3. A background command's input
/// would be /dev/null without the explicit redirection.
/// The shell's standard error is /dev/null: it and the supervisor outlive
/// this process should it die, and swift test reads this process's output
/// until every holder of the pipe has closed it.
final class ShellParentedSupervisor {
    let parent: pid_t
    let supervisor: pid_t
    let reports: [ChildReport]
    let agent: SSHAgentServer
    private let input: Int32

    init(key: SSHPrivateKey, username: String, directory: String, options: SupervisorOptions) throws {
        agent = try SSHAgentServer(hops: [SSHAgentHop(username: username, key: key, trustsHostKey: { _ in true })])
        let quoted = ([SystemSSHEngineTests.supervisor.path] + options.arguments).map { "'\($0)'" }
            .joined(separator: " ")
        let stdin = try Spawn.pipe()
        let stdout = try Spawn.pipe()
        parent = try Spawn.start(
            "/bin/sh", arguments: ["sh", "-c", "exec 9<&0; \(quoted) <&9 & echo \"supervisor $!\"; wait"],
            environment: ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory()],
            stdin: .descriptor(stdin.read), stdout: .descriptor(stdout.write), stderr: .devNull, newSession: false,
            directory: directory, descriptors: agent.descriptors)
        close(stdin.read)
        close(stdout.write)
        input = stdin.write
        let output = FileHandle(fileDescriptor: stdout.read, closeOnDealloc: true)
        var text = ""
        var reports: [ChildReport] = []
        for _ in 0..<500 where !reports.contains(where: { $0.role == .ssh }) {
            let data = output.availableData
            if data.isEmpty { break }
            text += String(decoding: data, as: UTF8.self)
            reports = text.split(separator: "\n").compactMap(ChildReport.init(line:))
        }
        self.reports = reports
        let line = try #require(text.split(separator: "\n").first { $0.hasPrefix("supervisor ") })
        supervisor = try #require(pid_t(line.dropFirst("supervisor ".count)))
        let group = try #require(reports.first { $0.role == .sentinel }).pid
        agent.start(peerCheck: try SSHAgentPeerCheck(requirement: SSHAgentPeerCheck.systemSSH, processGroup: group))
    }

    deinit {
        agent.close()
        close(input)
        var ignored: Int32 = 0
        waitpid(parent, &ignored, WNOHANG)
    }
}

/// The path of the file `descriptor` of process `pid` has open, or nil
/// when it is not a file, such as a pipe, by the call `lsof` uses
/// (libproc.h).
func openPath(of pid: pid_t, descriptor: Int32) -> String? {
    var info = vnode_fdinfowithpath()
    let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
    guard proc_pidfdinfo(pid, descriptor, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return nil }
    return withUnsafeBytes(of: info.pvip.vip_path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
}

/// The processes `parent` started, by the call `ps` uses (libproc.h).
func childProcesses(of parent: pid_t) -> [ProcessIdentity] {
    var pids = [pid_t](repeating: 0, count: 64)
    let count = pids.withUnsafeMutableBytes {
        proc_listchildpids(parent, $0.baseAddress, Int32($0.count))
    }
    return pids.prefix(max(0, Int(count))).compactMap(ProcessIdentity.of(pid:))
}

/// Every process started under `root`, children first, by walking
/// `proc_listchildpids` down the tree.
func descendantProcesses(of root: pid_t) -> [ProcessIdentity] {
    childProcesses(of: root).flatMap { [$0] + descendantProcesses(of: $0.pid) }
}

/// Records the name of every process under each supervisor in `log`, every
/// few milliseconds on its own thread, until stopped.
final class ProcessTreeWatcher: @unchecked Sendable {
    private let log: SystemSSHProcessLog
    private let lock = NSLock()
    private var names = Set<String>()
    private var stopped = false
    private let done = DispatchSemaphore(value: 0)

    init(log: SystemSSHProcessLog) { self.log = log }

    func start() {
        Thread { [self] in
            while !lock.withLock({ stopped }) {
                look()
                usleep(2_000)
            }
            look()
            done.signal()
        }.start()
    }

    private func look() {
        for entry in log.entries() where entry.process.path.hasSuffix("/berrydb-ssh-supervisor") {
            let found = descendantProcesses(of: entry.process.pid).map { ($0.path as NSString).lastPathComponent }
            lock.withLock { names.formUnion(found) }
        }
    }

    /// Stops the watch after one last look and returns every name seen.
    @discardableResult
    func stop() -> Set<String> {
        lock.withLock { stopped = true }
        done.wait()
        return lock.withLock { names }
    }
}

/// The system SSH engine end to end: the built supervisor, the real ssh of
/// /usr/bin signing in through the agent of this process, and a local sshd.
@Suite("System SSH engine against a local sshd", .serialized)
struct SystemSSHEngineTests {
    static let supervisor = Bundle(for: LocalSSHServer.self).bundleURL.deletingLastPathComponent()
        .appendingPathComponent("berrydb-ssh-supervisor")

    private func engine(log: SystemSSHProcessLog, socketBase: String = NSTemporaryDirectory()) -> SystemSSHEngine {
        SystemSSHEngine(
            supervisor: Self.supervisor, processLog: log, readinessTimeout: .seconds(240), socketBase: socketBase)
    }

    /// The error `body` throws, or nil, without `SSHUnreachable` around it.
    private func failure(_ body: () async throws -> Void) async -> (any Error)? {
        do {
            try await body()
            return nil
        } catch {
            return SSHUnreachable.reason(of: error)
        }
    }

    /// In the folder of the sshd, which goes with it.
    private func makeLog(_ server: LocalSSHServer) -> SystemSSHProcessLog {
        SystemSSHProcessLog(fileURL: server.directory.appendingPathComponent("ssh-processes-\(UUID().uuidString)"))
    }

    /// Opens a tunnel through `server` to the server's own port and reads
    /// the SSH greeting through it.
    private func greeting(
        _ server: LocalSSHServer, knownHosts: KnownHostsStore, log: SystemSSHProcessLog,
        credential: SSHCredential? = nil
    ) async throws -> String {
        let tunnel = try await SSHTunnel.open(
            hop: try server.hop(credential: credential, knownHosts: knownHosts), targetHost: "127.0.0.1",
            targetPort: server.port, engine: engine(log: log))
        defer { Task { await tunnel.close() } }
        let line = try await readGreeting(port: tunnel.localPort)
        await tunnel.close()
        return line
    }

    @Test func anAgreedKeyIsKeptInFullAndLaterConnectsCheckItStrictly() async throws {
        let server = try LocalSSHServer()
        let store = makeIsolatedKnownHosts()
        let log = makeLog(server)

        #expect(try await greeting(server, knownHosts: store, log: log).hasPrefix("SSH-2.0-OpenSSH"))
        #expect(store.storedFingerprint(host: "127.0.0.1", port: server.port) == server.hostKeyFingerprint)
        let key = try #require(store.storedKey(host: "127.0.0.1", port: server.port))
        #expect(key.algorithm == "ssh-rsa")
        #expect(SystemSSHConfig.HostKeyCheck.from(store, host: "127.0.0.1", port: server.port) == .pinnedKey(key))

        #expect(try await greeting(server, knownHosts: store, log: log).hasPrefix("SSH-2.0-OpenSSH"))
        #expect(log.entries().isEmpty)
    }

    /// The key stays in the person's agent, which signs for the one the
    /// connection chose and is asked for no other.
    @Test(arguments: ["ed25519", "rsa"])
    func aKeyOfThePersonsAgentSignsIn(type: String) async throws {
        let server = try LocalSSHServer()
        let key = try FakeSSHAgent.fixture(type)
        let fake = try FakeSSHAgent.holding([key, try FakeSSHAgent.fixture("ecdsa-p256")])
        let line = try await greeting(
            server, knownHosts: makeIsolatedKnownHosts(), log: makeLog(server),
            credential: .identity(try fake.identity()))
        #expect(line.hasPrefix("SSH-2.0-OpenSSH"))
        let signed = fake.requests.filter { $0.first == SSHAgentMessage.signRequest }
        #expect(signed.count == 1)
        let expected = [SSHAgentMessage.signRequest] + SSHWire.string(key.publicKeyBlob)
        #expect(signed.first?.starts(with: expected) == true)
    }

    /// The error names the agent and the key, not the server's refusal of a
    /// key nothing was signed with, and nothing tries again by itself.
    @Test func anAgentThatRefusesToSignIsNamed() async throws {
        let server = try LocalSSHServer()
        let key = try FakeSSHAgent.fixture("ed25519")
        let fake = try FakeSSHAgent { message in
            message.first == SSHAgentMessage.requestIdentities
                ? FakeSSHAgent.identities([(key.publicKeyBlob, "work")]) : [SSHAgentMessage.failure]
        }
        let credential = SSHCredential.identity(try fake.identity())
        do {
            _ = try await engine(log: makeLog(server)).connect(
                to: try server.hop(credential: credential, knownHosts: makeIsolatedKnownHosts()),
                forwardingTo: SSHForwardTarget(host: "127.0.0.1", port: server.port))
            Issue.record("signed in without a signature")
        } catch {
            #expect(error.localizedDescription.contains("work"))
            #expect(error.localizedDescription.contains("the SSH agent refused"))
            // One a later try could mend comes inside `SSHUnreachable`.
            #expect(error is DriverError)
        }
    }

    /// A connection that waits for the person ends when they cancel it.
    @Test func aWaitForThePersonsAgentIsCancelled() async throws {
        let server = try LocalSSHServer()
        let key = try FakeSSHAgent.fixture("ed25519")
        let fake = try FakeSSHAgent { message in
            message.first == SSHAgentMessage.requestIdentities
                ? FakeSSHAgent.identities([(key.publicKeyBlob, "work")]) : nil
        }
        let (events, report) = AsyncStream<SSHTunnelProgress>.makeStream()
        let credential = SSHCredential.identity(try fake.identity { report.yield($0) })
        let (store, log) = (makeIsolatedKnownHosts(), makeLog(server))
        let connecting = Task {
            try await greeting(server, knownHosts: store, log: log, credential: credential)
        }
        // Ends the test when the wait is never reported.
        let limit = Task {
            try await Task.sleep(for: .seconds(240))
            report.finish()
        }
        var isWaiting = false
        for await event in events where event == .waitingForAgent {
            isWaiting = true
            break
        }
        limit.cancel()
        #expect(isWaiting)
        connecting.cancel()
        do {
            _ = try await connecting.value
            Issue.record("a cancelled connection opened")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(log.entries().isEmpty)
    }

    /// Checking that ssh is ready must not open a connection to the
    /// target: a database logs one that closes without data as an error,
    /// and MySQL counts it toward `max_connect_errors`.
    @Test func theTargetSeesNoConnectionBeforeTheFirstClient() async throws {
        let server = try LocalSSHServer()
        let target = try CountingTarget()
        let tunnel = try await SSHTunnel.open(
            hop: try server.hop(knownHosts: makeIsolatedKnownHosts()), targetHost: "127.0.0.1",
            targetPort: target.port, engine: engine(log: makeLog(server)))
        try await Task.sleep(for: .milliseconds(500))
        #expect(target.connections == 0)
        #expect(try await readGreeting(port: tunnel.localPort) == "target")
        #expect(target.connections == 1)
        await tunnel.close()
    }

    /// What a run prints for a test it skips because the ssh of this Mac does
    /// not ask before it opens a forward. A green run then says nothing about
    /// sharing.
    private static let notShared = Comment(
        rawValue: "SHARING ONE SSH IS NOT TESTED HERE: it needs OpenSSH 10.3 to 10.6, and this Mac has "
            + SSHAlgorithmSupport.version())

    /// Printed by a test that does run with sharing.
    private func sayShared(_ test: String = #function) {
        print("SHARING ONE SSH IS TESTED HERE: \(test) with \(SSHAlgorithmSupport.version())")
    }

    /// The tunnels to several databases use one ssh, signed in once, also
    /// after a drop.
    @Test(.enabled(if: SSHForwardControl.isAvailable, SystemSSHEngineTests.notShared))
    func databasesBehindTheSameServersShareASignIn() async throws {
        sayShared()
        try await openTwoDatabases(shares: true)
    }

    /// With an ssh that does not ask first, each database has an ssh of its
    /// own, which signs in again after a drop.
    @Test func withoutSharingEachDatabaseHasAnSSHOfItsOwn() async throws {
        try await openTwoDatabases(shares: false)
    }

    private func openTwoDatabases(shares: Bool) async throws {
        let server = try LocalSSHServer()
        let (one, other) = (try CountingTarget(), try CountingTarget())
        let log = makeLog(server)
        let knownHosts = makeIsolatedKnownHosts()
        let hop = try server.hop(knownHosts: knownHosts)
        var engine = self.engine(log: log)
        engine.sharesSignIn = { shares }
        let system: any SSHTransportEngine = engine
        let registry = SSHRouteRegistry()
        let key = SSHRouteRegistry.Key(
            SSHConfig(host: hop.host, port: hop.port, username: hop.username), knownHosts: knownHosts)

        var opened: [SSHTunnel] = []
        var leased: [SSHSharedRoute] = []
        for port in [one.port, one.port, other.port] {
            let address = SSHForwardTarget(host: "127.0.0.1", port: port)
            let connect: SSHSharedRoute.Connect = { request in
                try await system.connect(through: [], to: hop, forwardingTo: request.target ?? address)
            }
            let lease = try await registry.lease(key, to: address) {
                let transport = try await system.connect(through: [], to: hop, forwardingTo: address)
                return SSHSharedRoute(transport: transport, pins: { [] }, connect: connect)
            }
            leased.append(lease.route)
            opened.append(try await SSHTunnel.listen(for: address, through: lease.route, release: lease.release))
        }
        let (tunnels, routes) = (opened, leased)
        #expect(routes[0] === routes[1])
        #expect((routes[0] === routes[2]) == shares)
        let before = supervisors(in: log)
        #expect(before.count == (shares ? 1 : 2))
        #expect(one.connections == 0 && other.connections == 0)
        #expect(try await greetings(of: tunnels, each: 3) == Array(repeating: "target", count: 9))
        #expect(one.connections == 6 && other.connections == 3)

        let dropped = tunnels.map(\.transport)
        for supervisor in before { kill(supervisor.pid, SIGKILL) }
        // A route hears of the end a moment after the process is gone.
        try await until {
            zip(routes, dropped).allSatisfy { route, first in
                !first.isConnected && !(route.status.isConnected && route.transport === first)
            }
        }
        for route in routes { try await route.waitUntilConnected() }
        #expect(try await greetings(of: tunnels, each: 1) == Array(repeating: "target", count: 3))
        #expect(supervisors(in: log).count == (shares ? 1 : 2))
        for tunnel in tunnels { await tunnel.close() }
        #expect(log.entries().isEmpty)
    }

    /// What `/usr/bin/ssh` ends with when it asks the ssh at `socket` for
    /// something, as any program of this user can.
    private func status(asking socket: String, _ arguments: [String]) throws -> Int32 {
        let pid = try Spawn.start(
            "/usr/bin/ssh", arguments: ["ssh", "-F", "none", "-S", socket] + arguments + ["x"],
            environment: ["PATH": "/usr/bin:/bin"], stdin: .devNull, stdout: .devNull, stderr: .devNull,
            newSession: false)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        return status
    }

    /// Another program of this user finds the control socket and gets nothing
    /// there, and the way to a database is there only while it is in use.
    @Test(.enabled(if: SSHForwardControl.isAvailable, SystemSSHEngineTests.notShared))
    func theControlSocketOpensNothingForOthers() async throws {
        sayShared()
        let server = try LocalSSHServer()
        let (one, other) = (try CountingTarget(), try CountingTarget())
        let base = server.directory.path
        let first = SSHForwardTarget(host: "127.0.0.1", port: one.port)
        let second = SSHForwardTarget(host: "127.0.0.1", port: other.port)
        let transport = try await engine(log: makeLog(server), socketBase: base).connect(
            through: [], to: try server.hop(knownHosts: makeIsolatedKnownHosts()), forwardingTo: first)
        let folders = try FileManager.default.contentsOfDirectory(atPath: base).filter { $0.hasPrefix("bs-") }
        let folder = base + "/" + (try #require(folders.first))
        let control = folder + "/m"
        #expect(transport.onlyTarget == nil)

        #expect(try status(asking: control, ["-O", "check"]) == 0)
        let stolen = folder + "/stolen"
        #expect(try status(asking: control, ["-O", "forward", "-L", "\(stolen):127.0.0.1:\(other.port)"]) != 0)
        #expect(try status(asking: control, ["-O", "forward", "-L", "./f1:127.0.0.1:\(other.port)"]) != 0)
        #expect(try status(asking: control, ["-O", "forward", "-D", "\(try LocalSSHServer.freePort())"]) != 0)
        #expect(try status(asking: control, ["-W", "127.0.0.1:\(other.port)"]) != 0)
        #expect(try status(asking: control, ["-O", "proxy"]) != 0)
        #expect(try status(asking: control, ["-O", "stop"]) != 0)
        #expect(try status(asking: control, ["-O", "exit"]) != 0)
        #expect(!FileManager.default.fileExists(atPath: stolen))
        #expect(!FileManager.default.fileExists(atPath: folder + "/f1"))

        try await transport.prepare(for: second)
        var info = stat()
        #expect(lstat(folder + "/f1", &info) == 0 && info.st_mode & 0o777 == 0o600)
        #expect(other.connections == 0)
        // Any program can close a way. One connection fails, and the next
        // one has it back.
        for (target, socket) in [(first, "./f"), (second, "./f1")] {
            _ = try status(asking: control, ["-O", "cancel", "-L", "\(socket):127.0.0.1:\(target.port)"])
            await #expect(throws: (any Error).self) {
                try await transport.openChannel(to: target) { $0.eventLoop.makeSucceededVoidFuture() }
            }
            try await transport.openChannel(to: target) { $0.eventLoop.makeSucceededVoidFuture() }
        }
        #expect(!FileManager.default.fileExists(atPath: folder + "/f"))
        #expect(transport.isConnected)

        // A second name for the socket outlives the first.
        #expect(link(folder + "/f2", folder + "/kept") == 0)
        Darwin.close(try SSHUserAgent.connection(to: folder + "/kept"))
        await transport.closeWays { $0 == second }
        #expect(!FileManager.default.fileExists(atPath: folder + "/f2"))
        #expect(throws: SSHUserAgent.Problem.self) { try SSHUserAgent.connection(to: folder + "/kept") }
        #expect(transport.isConnected)
        try await transport.openChannel(to: second) { $0.eventLoop.makeSucceededVoidFuture() }

        let long = SSHForwardTarget(host: String(repeating: "h", count: 200), port: 5432)
        await #expect(throws: DriverError.self) { try await transport.prepare(for: long) }
        #expect(transport.isConnected)
        await transport.close()
        #expect(!FileManager.default.fileExists(atPath: folder))
    }

    /// Only ssh's own words about its control socket count, not text that
    /// names it, such as in a server's banner.
    @Test(arguments: [
        ("muxserver_listen: link mux listener ./m.9ULdLjsy1UeoqnGH => ./m: Operation not permitted", true),
        ("x\r\nunix_listener: cannot bind to path ./m.9ULdLjsy1UeoqnGH: Operation not permitted\r\n", true),
        ("Welcome. See ./m.txt", false), ("read ./m.txt about the mux listener ./m.", false), ("", false),
    ])
    func theWordsOfSSHAboutItsControlSocketAreFound(stderr: String, isMissing: Bool) {
        #expect(SystemSSHEngine.saysNoControlSocket(stderr) == isMissing)
    }

    @Test func sshReadsTheFileThatTheAppWrote() throws {
        let folder = URL(fileURLWithPath: "/tmp/bse-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let place = folder.appendingPathComponent("config").path
        let file = try SSHWrittenFile("written", at: place)
        #expect(open(place, O_WRONLY) == -1)
        #expect(try String(contentsOfFile: file.path, encoding: .utf8) == "written")
        #expect(file.isUnchanged)

        #expect(rename(place, place + ".old") == 0)
        try "other".write(toFile: place, atomically: false, encoding: .utf8)
        #expect(try String(contentsOfFile: file.path, encoding: .utf8) == "written")
        #expect(!file.isUnchanged)
        #expect(throws: (any Error).self) { try SSHWrittenFile("again", at: place) }
    }

    /// Its own content may change only after its mode, which shows.
    @Test func aFileThatIsMadeWritableCountsAsChanged() throws {
        let folder = URL(fileURLWithPath: "/tmp/bse-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let place = folder.appendingPathComponent("config").path
        let file = try SSHWrittenFile("written", at: place)
        #expect(chmod(place, 0o600) == 0 && chmod(place, 0o400) == 0)
        #expect(!file.isUnchanged)
    }

    @Test func theTrialOfHardLinksLeavesNothingBehind() throws {
        let folder = URL(fileURLWithPath: "/tmp/bse-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(SystemSSHFiles(directory: folder.path).takeHardLinks())
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        #expect(!SystemSSHFiles(directory: folder.path + "/missing").takeHardLinks())
    }

    /// ssh ends itself when it cannot make its control socket. The connect
    /// then goes on without one, and so does the next.
    @Test func aRefusedControlSocketLeavesOneTargetForEachSSH() async throws {
        let server = try LocalSSHServer()
        let target = try CountingTarget()
        // Denies the hard link that gives the socket its name.
        let script = server.directory.appendingPathComponent("supervisor.sh")
        try """
            #!/bin/sh
            exec /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny file-link)' '\(Self.supervisor.path)' "$@"
            """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let engine = SystemSSHEngine(
            supervisor: script, processLog: makeLog(server), readinessTimeout: .seconds(240),
            sharesSignIn: { true })
        for _ in 0..<2 {
            let tunnel = try await SSHTunnel.open(
                hop: try server.hop(knownHosts: makeIsolatedKnownHosts()), targetHost: "127.0.0.1",
                targetPort: target.port, engine: engine)
            #expect(tunnel.transport.onlyTarget == SSHForwardTarget(host: "127.0.0.1", port: target.port))
            #expect(try await readGreeting(port: tunnel.localPort) == "target")
            await tunnel.close()
        }
    }

    private func supervisors(in log: SystemSSHProcessLog) -> [ProcessIdentity] {
        log.entries().map(\.process).filter { $0.path.hasSuffix("/berrydb-ssh-supervisor") }
    }

    private func greetings(of tunnels: [SSHTunnel], each count: Int) async throws -> [String] {
        try await withThrowingTaskGroup(of: String.self) { group in
            for tunnel in tunnels {
                let port = tunnel.localPort
                for _ in 0..<count { group.addTask { try await readGreeting(port: port) } }
            }
            var greetings: [String] = []
            for try await greeting in group { greetings.append(greeting) }
            return greetings
        }
    }

    /// The sandbox puts the temporary folder inside the app's container,
    /// whose path grows with the account name; `sun_path` holds 104 bytes.
    /// ssh and the supervisor run in the connection folder and name the
    /// sockets relative to it: ssh the forward and agent sockets, the
    /// supervisor the agent socket it binds for the app. The app connects by
    /// the full path, which macOS takes up to 252 bytes long.
    @Test func aConnectionFolderTooDeepForASocketPathStillWorks() async throws {
        let server = try LocalSSHServer()
        let base = server.directory.appendingPathComponent(String(repeating: "d", count: 120)).path
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        let tunnel = try await SSHTunnel.open(
            hop: try server.hop(knownHosts: makeIsolatedKnownHosts()), targetHost: "127.0.0.1",
            targetPort: server.port, engine: engine(log: makeLog(server), socketBase: base))
        #expect(try await readGreeting(port: tunnel.localPort).hasPrefix("SSH-2.0-OpenSSH"))
        await tunnel.close()
    }

    @Test func aMatchingFingerprintPinConnectsAndGainsTheFullKey() async throws {
        let server = try LocalSSHServer()
        let store = makeIsolatedKnownHosts()
        store.record(host: "127.0.0.1", port: server.port, fingerprint: server.hostKeyFingerprint)

        #expect(try await greeting(server, knownHosts: store, log: makeLog(server)).hasPrefix("SSH-2.0-OpenSSH"))
        #expect(store.storedKey(host: "127.0.0.1", port: server.port)?.fingerprint == server.hostKeyFingerprint)
    }

    @Test func anotherFingerprintPinIsReportedAsAChangedKey() async throws {
        let server = try LocalSSHServer()
        let store = makeIsolatedKnownHosts()
        let pinned = "SHA256:3ElirzsmfOTDvg4Zlnwa5NvYlVCWE6srOd1em9eawXE"
        store.record(host: "127.0.0.1", port: server.port, fingerprint: pinned)

        let error = await failure {
            _ = try await greeting(server, knownHosts: store, log: makeLog(server))
        }
        #expect(error.map { error -> Bool in
            guard case DriverError.sshHostKeyChanged(_, let port, let stored, let presented) = error else { return false }
            return port == server.port && stored == pinned && presented == server.hostKeyFingerprint
        } == true, "got \(String(describing: error))")
        #expect(store.storedFingerprint(host: "127.0.0.1", port: server.port) == pinned)
    }

    @Test func anotherPinnedKeyIsReportedAsAChangedKey() async throws {
        let server = try LocalSSHServer()
        let store = makeIsolatedKnownHosts()
        let other = SSHHostPublicKey(wireBlob: Data(SSHWire.string(Array("ssh-ed25519".utf8))
            + SSHWire.string([UInt8](repeating: 9, count: 32))))!
        store.record(host: "127.0.0.1", port: server.port, key: other)

        let error = await failure {
            _ = try await greeting(server, knownHosts: store, log: makeLog(server))
        }
        #expect(error.map { error -> Bool in
            guard case DriverError.sshHostKeyChanged(_, _, let stored, let presented) = error else { return false }
            return stored == other.fingerprint && presented == server.hostKeyFingerprint
        } == true, "got \(String(describing: error))")
    }

    @Test func aKeyTheServerDoesNotAuthorizeFailsWithSSHsReason() async throws {
        let server = try LocalSSHServer()
        let keyPath = server.directory.appendingPathComponent("stranger").path
        try LocalSSHServer.run("/usr/bin/ssh-keygen", ["-q", "-t", "rsa", "-b", "2048", "-N", "", "-f", keyPath])
        guard case .decoded(let stranger) = try SSHPrivateKey.prepare(
            fileContents: try Data(contentsOf: URL(fileURLWithPath: keyPath)), passphrase: nil)
        else { throw SSHKeyError.malformed }

        let error = await failure {
            _ = try await greeting(
                server, knownHosts: makeIsolatedKnownHosts(), log: makeLog(server), credential: .privateKey(stranger))
        }
        #expect(error.map { error -> Bool in
            guard case DriverError.connectionFailed(let message) = error else { return false }
            return message.hasSuffix("Permission denied (publickey).")
        } == true, "got \(String(describing: error))")
    }

    @Test(arguments: ["ed25519", "ecdsa-p256", "ecdsa-p384", "ecdsa-p521"])
    func aKeyOfAnotherTypeSignsIn(type: String) async throws {
        let server = try LocalSSHServer()
        guard case .decoded(let key) = try SSHPrivateKey.prepare(
            fileContents: try OpenSSHKeyFixtures.unencrypted(type), passphrase: nil)
        else { throw SSHKeyError.malformed }
        let line = try await greeting(
            server, knownHosts: makeIsolatedKnownHosts(), log: makeLog(server), credential: .privateKey(key))
        #expect(line.hasPrefix("SSH-2.0-OpenSSH_"), "read through the tunnel: \(line)")
    }

    /// ssh could only get a password through its askpass program, another
    /// process; the engine refuses before it starts one.
    @Test func aPasswordIsRefusedBeforeAnyProcessStarts() async throws {
        let server = try LocalSSHServer()
        let log = makeLog(server)
        let error = await failure {
            _ = try await greeting(
                server, knownHosts: makeIsolatedKnownHosts(), log: log, credential: .password("secret"))
        }
        guard case DriverError.connectionFailed(let message)? = error as? DriverError else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(message == "SSH: the system ssh engine signs in with a private key only")
        #expect(!FileManager.default.fileExists(atPath: log.fileURL.path))
    }

    @Test func closingEndsTheSupervisorAndSSH() async throws {
        let server = try LocalSSHServer()
        let log = makeLog(server)
        let tunnel = try await SSHTunnel.open(
            hop: try server.hop(knownHosts: makeIsolatedKnownHosts()), targetHost: "127.0.0.1",
            targetPort: server.port, engine: engine(log: log))
        let processes = log.entries().map(\.process)
        #expect(Set(processes.map { ($0.path as NSString).lastPathComponent })
            == ["berrydb-ssh-supervisor", "sleep", "ssh"])
        #expect(processes.allSatisfy { $0.isRunning })

        await tunnel.close()
        #expect(!tunnel.transport.isConnected)
        #expect(!processes.contains { $0.isRunning })
        #expect(log.entries().isEmpty)
    }

    /// The decrypted key never leaves this process: no ssh-agent or ssh-add
    /// runs anywhere under the supervisor, while ssh signs in or after.
    @Test(arguments: ["rsa", "ed25519"])
    func noSSHAgentOrSSHAddEverRuns(type: String) async throws {
        let server = try LocalSSHServer()
        let log = makeLog(server)
        guard case .decoded(let key) = try SSHPrivateKey.prepare(
            fileContents: try OpenSSHKeyFixtures.unencrypted(type), passphrase: nil)
        else { throw SSHKeyError.malformed }
        let watcher = ProcessTreeWatcher(log: log)
        watcher.start()
        let tunnel: SSHTunnel
        do {
            tunnel = try await SSHTunnel.open(
                hop: try server.hop(credential: .privateKey(key), knownHosts: makeIsolatedKnownHosts()),
                targetHost: "127.0.0.1", targetPort: server.port, engine: engine(log: log))
        } catch {
            watcher.stop()
            throw error
        }
        let seen = watcher.stop()
        #expect(seen.contains("ssh"), "the watch never saw ssh: \(seen)")
        // On first use ssh runs the supervisor's own executable as its
        // askpass program, to answer the host key question.
        #expect(seen.isSubset(of: ["sleep", "ssh", "berrydb-ssh-supervisor"]), "\(seen)")
        #expect(try await readGreeting(port: tunnel.localPort).hasPrefix("SSH-2.0-OpenSSH"))
        await tunnel.close()
    }

    /// Once ssh has signed in, the agent stops serving: it closes as soon
    /// as the forward listens, before the connect does anything else, its
    /// socket is gone and nothing can connect to it. The tunnel goes on
    /// carrying new connections without it.
    @Test func theAgentStopsServingOnceTheTunnelIsReady() async throws {
        let server = try LocalSSHServer()
        let base = server.directory.path
        let steps = ConnectSteps()
        var engine = engine(log: makeLog(server), socketBase: base)
        engine.steps = steps.record
        let tunnel = try await SSHTunnel.open(
            hop: try server.hop(knownHosts: makeIsolatedKnownHosts()), targetHost: "127.0.0.1",
            targetPort: server.port, engine: engine)
        #expect(steps.all == [.listening, .agentClosed, .connected])
        let folders = try FileManager.default.contentsOfDirectory(atPath: base).filter { $0.hasPrefix("bs-") }
        let folder = try #require(folders.first)
        #expect(!FileManager.default.fileExists(atPath: SystemSSHFiles(directory: base + "/" + folder).agentSocket(at: 0)))

        for _ in 0..<2 {
            #expect(try await readGreeting(port: tunnel.localPort).hasPrefix("SSH-2.0-OpenSSH"))
        }
        #expect(tunnel.transport.isConnected)
        await tunnel.close()
    }

    /// The settings are checked once more when ssh listens, before the tunnel
    /// carries anything.
    @Test(arguments: ["config", "known_hosts"])
    func aConnectEndsWhereTheFilesOfSSHWereChanged(name: String) async throws {
        let server = try LocalSSHServer()
        let base = server.directory.path
        let store = makeIsolatedKnownHosts()
        // The first connect turns the pinned fingerprint into the full key,
        // after which ssh only reads its known hosts.
        let first = try await SSHTunnel.open(
            hop: try server.hop(knownHosts: store), targetHost: "127.0.0.1", targetPort: server.port,
            engine: engine(log: makeLog(server), socketBase: base))
        await first.close()
        var changing = engine(log: makeLog(server), socketBase: base)
        changing.steps = { step in
            guard step == .listening else { return }
            let folders = (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? []
            for folder in folders where folder.hasPrefix("bs-") { chmod("\(base)/\(folder)/\(name)", 0o600) }
        }
        let error = await failure {
            _ = try await changing.connect(
                through: [], to: try server.hop(knownHosts: store),
                forwardingTo: SSHForwardTarget(host: "127.0.0.1", port: server.port))
        }
        #expect("\(String(describing: error))".contains("changed the settings that BerryDB wrote for ssh"), "\(String(describing: error))")
    }

    /// The agent signs for no server once the files are not the app's.
    @Test func theAgentGivesNoSignatureForChangedFiles() throws {
        let hop = SSHHop(
            host: "10.0.0.1", port: 22, username: "berry", credential: try LocalSSHServer.fixtureRSAKey(),
            knownHosts: makeIsolatedKnownHosts())
        let identity = try #require(hop.credential.systemIdentity)
        // Any key can stand for the server's.
        let hostKey = try #require(SSHHostPublicKey(wireBlob: Data(identity.publicKeyBlob)))
        for isAsWritten in [true, false] {
            let served = SystemSSHEngine.agentHops(
                route: [hop], keys: [identity], legacy: [[]], checks: [.pinnedKey(hostKey)],
                outcomes: [SSHAgentOutcome()], isAsWritten: { isAsWritten })
            #expect(served[0].trustsHostKey(hostKey) == isAsWritten)
        }
    }

    /// A connect that fails stops the agent before it waits for the
    /// supervisor to end ssh, which can take seconds. Here ssh never gets
    /// the server's greeting from a port that accepts and stays silent, so
    /// the readiness timeout fails the connect with ssh still running.
    @Test func aFailedConnectStopsTheAgentBeforeTheSupervisor() async throws {
        let silent = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(silent) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let listening = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(silent, $0, length) == 0 && listen(silent, 4) == 0 && getsockname(silent, $0, &length) == 0
            }
        }
        try #require(listening)
        let hop = SSHHop(
            host: "127.0.0.1", port: Int(UInt16(bigEndian: address.sin_port)), username: NSUserName(),
            credential: try LocalSSHServer.fixtureRSAKey(), knownHosts: makeIsolatedKnownHosts(), keepAlive: .standard)
        let folder = URL(fileURLWithPath: "/tmp/bse-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let steps = ConnectSteps()
        var engine = SystemSSHEngine(
            supervisor: Self.supervisor,
            processLog: SystemSSHProcessLog(fileURL: folder.appendingPathComponent("ssh-processes")),
            readinessTimeout: .seconds(2), socketBase: folder.path)
        engine.steps = steps.record

        let error = await failure {
            _ = try await engine.connect(
                through: [], to: hop, forwardingTo: SSHForwardTarget(host: "127.0.0.1", port: hop.port))
        }
        guard case DriverError.connectionFailed(let message)? = error as? DriverError else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(message.hasPrefix("SSH: ssh did not open the tunnel in time"), "\(message)")
        #expect(steps.all == [.agentClosed, .supervisorStopped])
    }

    /// A timed-out connect quotes what ssh printed before the deadline, not
    /// what it printed while being stopped: once the agent closes, ssh
    /// falls back to the public key file and prints "Permission denied
    /// (publickey)", which would make the timeout read as a refused key.
    /// A script stands in for the supervisor: it prints one line, waits for
    /// its input to close, as `stop` does, then prints the refusal.
    @Test func aTimedOutConnectQuotesOnlyWhatSSHPrintedBeforeTheDeadline() async throws {
        let folder = URL(fileURLWithPath: "/tmp/bse-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appendingPathComponent("supervisor")
        try """
            #!/bin/sh
            echo 'ssh: connecting' >&2
            cat >/dev/null
            echo 'user@127.0.0.1: Permission denied (publickey).' >&2
            exit 255
            """.write(to: script, atomically: true, encoding: .utf8)
        chmod(script.path, 0o755)
        let hop = SSHHop(
            host: "127.0.0.1", port: 22, username: NSUserName(), credential: try LocalSSHServer.fixtureRSAKey(),
            knownHosts: makeIsolatedKnownHosts(), keepAlive: .standard)
        let engine = SystemSSHEngine(
            supervisor: script,
            processLog: SystemSSHProcessLog(fileURL: folder.appendingPathComponent("ssh-processes")),
            readinessTimeout: .seconds(2), socketBase: folder.path)

        let error = await failure {
            _ = try await engine.connect(through: [], to: hop, forwardingTo: SSHForwardTarget(host: "127.0.0.1", port: 22))
        }
        guard case DriverError.connectionFailed(let message)? = error as? DriverError else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(message.hasPrefix("SSH: ssh did not open the tunnel in time"), "\(message)")
        #expect(message.contains("ssh: connecting"), "\(message)")
        #expect(!message.contains("Permission denied"), "\(message)")
    }

    /// The sshd outlives this process should it die, so it must hold none
    /// of the pipes swift test reads this process's output from.
    @Test func theLocalSSHDHoldsNoneOfThisProcesssStandardDescriptors() throws {
        let server = try LocalSSHServer()
        for descriptor in Int32(0)...2 {
            #expect(openPath(of: server.pid, descriptor: descriptor) == "/dev/null", "descriptor \(descriptor)")
        }
    }

    /// The supervisor and the app killed together, with the real ssh signed
    /// in and its forward listening. The supervisor runs under a shell that
    /// stands in for the app, so no reap thread of this process ends what is
    /// left: only the kernel's hangup of the orphaned process group can.
    @Test func theRealSSHEndsWhenTheSupervisorAndItsParentAreKilledTogether() async throws {
        let server = try LocalSSHServer()
        let hop = try server.hop(knownHosts: makeIsolatedKnownHosts())
        guard case .privateKey(let key) = hop.credential, case .rsa = key.material else {
            Issue.record("not an RSA key")
            return
        }
        let directory = try SSHTunnel.makeSocketDirectory(prefix: "bs-")
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let files = SystemSSHFiles(directory: directory)
        let config = SystemSSHConfig(
            host: hop.host, port: hop.port, username: hop.username,
            target: SSHForwardTarget(host: "127.0.0.1", port: server.port), forwardSocketPath: files.forwardSocket,
            keepAlive: .standard, hostKeyCheck: .pinnedFingerprint(server.hostKeyFingerprint), agentSocketPath: SupervisorOptions.agentSocketName(0),
            publicKeyPath: files.publicKey(at: 0), knownHostsPath: files.knownHosts)
        try files.write(config.render(), to: files.config)
        try files.write("", to: files.knownHosts)
        try files.write("ssh-rsa \(Data(key.publicKeyBlob).base64EncodedString())\n", to: files.publicKey(at: 0))
        let options = SupervisorOptions(
            configPath: files.config, alias: SystemSSHConfig.alias(0),
            askpass: .init(hosts: [AskpassHost(alias: "hop0", pin: server.hostKeyFingerprint)], reportDirectory: directory))

        let started = try ShellParentedSupervisor(
            key: key, username: hop.username, directory: directory, options: options)
        let processes = try started.reports.map { report in try #require(ProcessIdentity.of(pid: report.pid)) }
        #expect(Set(processes.map { ($0.path as NSString).lastPathComponent }) == ["sleep", "ssh"])
        for _ in 0..<7_500 where !FileManager.default.fileExists(atPath: files.forwardSocket) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(FileManager.default.fileExists(atPath: files.forwardSocket), "ssh never listened")
        started.agent.close()

        kill(started.supervisor, SIGKILL)
        kill(started.parent, SIGKILL)
        for _ in 0..<7_500 where processes.contains(where: { $0.isRunning }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!processes.contains { $0.isRunning })
    }

    /// The supervisor killed outright cannot end its children; the kernel
    /// hangs up their orphaned process group, the app ends any left when
    /// it reaps the supervisor, and reports the tunnel down.
    @Test func aKilledSupervisorLeavesNoProcessBehind() async throws {
        let server = try LocalSSHServer()
        let log = makeLog(server)
        let tunnel = try await SSHTunnel.open(
            hop: try server.hop(knownHosts: makeIsolatedKnownHosts()), targetHost: "127.0.0.1",
            targetPort: server.port, engine: engine(log: log))
        let processes = log.entries().map(\.process)
        #expect(Set(processes.map { ($0.path as NSString).lastPathComponent })
            == ["berrydb-ssh-supervisor", "sleep", "ssh"])
        let supervisor = try #require(processes.first { $0.path.hasSuffix("/berrydb-ssh-supervisor") })
        let ended = DisconnectSignal()
        tunnel.transport.onDisconnect { ended.fire() }

        kill(supervisor.pid, SIGKILL)
        for _ in 0..<7_500 where processes.contains(where: { $0.isRunning }) || tunnel.transport.isConnected {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!processes.contains { $0.isRunning })
        #expect(!tunnel.transport.isConnected)
        #expect(log.entries().isEmpty)
        await tunnel.close()
    }
}


/// The steps of one connect, in order.
final class ConnectSteps: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [SystemSSHEngine.ConnectStep] = []

    var all: [SystemSSHEngine.ConnectStep] { lock.withLock { steps } }

    var record: @Sendable (SystemSSHEngine.ConnectStep) -> Void {
        { [self] step in lock.withLock { steps.append(step) } }
    }
}
