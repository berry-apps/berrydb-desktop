import BerryDriverKit
import BerrySSHSupervisorCore
import Darwin
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix

/// Connects through the `/usr/bin/ssh` that ships with macOS, which signs
/// in with RSA keys and accepts RSA host keys and older algorithms. It
/// signs in with a private key of any type the in-house decoder reads, and
/// never with a password.
///
/// ssh runs under `berrydb-ssh-supervisor`, a helper in the app bundle that
/// the app starts in a session of its own: it starts ssh-agent, loads the
/// key into it, runs ssh, and ends both when the app goes away. The key is
/// decrypted in this process by the in-house decoder, and only the
/// decrypted key leaves it, on the supervisor's standard input and from
/// there through a pipe into ssh-agent; its passphrase never does. ssh
/// reads the key from the agent, so no private key is written to disk,
/// and the agent ends as soon as ssh has signed in.
///
/// ssh forwards one Unix domain socket, in a folder only this user can
/// enter, to the target (`LocalForward`). Each channel the tunnel opens is
/// a connection to that socket, or to a port on 127.0.0.1 when the
/// socket's path is too long to connect to.
struct SystemSSHEngine: SSHTransportEngine {
    let supervisor: URL
    var processLog: SystemSSHProcessLog = .standard()
    /// How long ssh has to sign in and start listening.
    var readinessTimeout: Duration = .seconds(60)
    /// Where each connection's folder is made.
    var socketBase: String = NSTemporaryDirectory()

    static let executableName = "berrydb-ssh-supervisor"

    /// The supervisor in `Contents/Helpers` of the running app, or next to
    /// the running executable as SwiftPM builds it, or nil when neither has
    /// one.
    static func bundledSupervisor(in bundle: Bundle = .main) -> URL? {
        var candidates = [bundle.bundleURL.appendingPathComponent("Contents/Helpers/\(executableName)")]
        if let executable = bundle.executableURL {
            candidates.append(executable.deletingLastPathComponent().appendingPathComponent(executableName))
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// How long the agent keeps the key. Signing in takes one signature;
    /// ssh never asks the agent again on the same connection, and the
    /// supervisor ends the agent once the tunnel is ready. This bounds
    /// the key's life should that never happen.
    static let keyLifetimeSeconds = 120

    func connect(
        through jumps: [SSHHop], to hop: SSHHop, forwardingTo target: SSHForwardTarget
    ) async throws -> any SSHTransport {
        guard jumps.isEmpty else {
            throw DriverError.connectionFailed("SSH: the system ssh does not connect through jump hosts yet")
        }
        // A password would have to reach ssh through its askpass program,
        // another process, which a secret never does.
        guard case .privateKey(let key) = hop.credential else {
            throw DriverError.connectionFailed("SSH: the system ssh engine signs in with a private key only")
        }
        let directory = try SSHTunnel.makeSocketDirectory(in: socketBase, prefix: "bs-")
        do {
            let files = SystemSSHFiles(directory: directory)
            // ssh, ssh-agent and ssh-add run in the connection folder and
            // name both sockets relative to it, so they fit in `sun_path`
            // however deep the folder is. The app cannot change its own
            // working folder, which all its threads share, so when the
            // forward socket's full path does not fit, it reaches the
            // target through a port on 127.0.0.1 instead, as every tunnel's
            // own local listener already is.
            let tcpPort = files.forwardSocketFits ? nil : try Self.freeLoopbackPort()
            let check = SystemSSHConfig.HostKeyCheck.from(hop.knownHosts, host: hop.host, port: hop.port)
            let config = SystemSSHConfig(
                host: hop.host, port: hop.port, username: hop.username, target: target,
                forwardSocketPath: SystemSSHFiles.forwardSocketName, keepAlive: hop.keepAlive ?? .standard,
                hostKeyCheck: check, agentSocketPath: SystemSSHFiles.agentSocketName, publicKeyPath: files.publicKey,
                knownHostsPath: files.knownHosts, tcpForwardPort: tcpPort)
            try files.write(config.render(), to: files.config)
            try files.write(config.knownHosts, to: files.knownHosts)
            try files.write("\(key.keyType) \(Data(key.publicKeyBlob).base64EncodedString())\n", to: files.publicKey)

            let options = SupervisorOptions(
                configPath: files.config, alias: SystemSSHConfig.alias, agentSocketPath: SystemSSHFiles.agentSocketName,
                keyLifetimeSeconds: Self.keyLifetimeSeconds,
                askpass: check.asks ? .init(pin: check.pinnedFingerprint, reportPath: files.presented) : nil)
            let process = try SupervisorProcess.start(supervisor, options: options, log: processLog, directory: directory)
            let keyFile = OpenSSHKeyEncoding.privateKeyPEM(key)
            process.send(key: keyFile)

            do {
                try await process.waitUntilListening(onSocket: files.forwardSocket, timeout: readinessTimeout)
                process.sendReady()
                if check.asks { try Self.recordHostKey(files: files, hop: hop) }
            } catch {
                await process.stop()
                throw Self.connectError(error, process: process, hop: hop, check: check, files: files)
            }
            let endpoint: SystemSSHTransport.Endpoint = tcpPort.map { .loopback(port: $0) } ?? .socket(files.forwardSocket)
            return SystemSSHTransport(process: process, endpoint: endpoint, directory: directory)
        } catch {
            try? FileManager.default.removeItem(atPath: directory)
            throw error
        }
    }

    /// A port on 127.0.0.1 nothing listens on now. Another process could
    /// take it before ssh does; ssh then fails to listen and exits
    /// (`ExitOnForwardFailure yes`), and the connect fails with its error.
    static func freeLoopbackPort() throws -> Int {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw DriverError.connectionFailed("SSH: cannot choose a local port") }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard bound else { throw DriverError.connectionFailed("SSH: cannot choose a local port") }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    /// Records in the store the key ssh accepted after asking. ssh writes it
    /// to the known_hosts file under the alias (observed with OpenSSH
    /// 10.6p1: "Permanently added 'hop0' (RSA) to the list of known
    /// hosts"). On first use this is the trust-on-first-use record; for a
    /// fingerprint-only pin it adds the full key, which hashes to the pin,
    /// since ssh accepted the pin as its answer. A key that another
    /// connection pinned differently in the meantime is refused.
    static func recordHostKey(files: SystemSSHFiles, hop: SSHHop) throws {
        let text = (try? String(contentsOfFile: files.knownHosts, encoding: .utf8)) ?? ""
        let keys = text.split(separator: "\n").compactMap { line -> SSHHostPublicKey? in
            let fields = line.split(separator: " ")
            guard fields.count >= 3, fields[0] == SystemSSHConfig.alias,
                  let blob = Data(base64Encoded: String(fields[2])), let key = SSHHostPublicKey(wireBlob: blob),
                  key.algorithm == fields[1]
            else { return nil }
            return key
        }
        guard keys.count == 1, let key = keys.first else {
            throw DriverError.connectionFailed("SSH: ssh accepted the host key but did not record it")
        }
        if case .mismatch(let stored) = hop.knownHosts.evaluate(host: hop.host, port: hop.port, key: key) {
            throw DriverError.sshHostKeyChanged(
                host: hop.host, port: hop.port, stored: stored, presented: key.fingerprint)
        }
    }

    static func connectError(
        _ error: any Error, process: SupervisorProcess, hop: SSHHop, check: SystemSSHConfig.HostKeyCheck,
        files: SystemSSHFiles
    ) -> any Error {
        if case SupervisorProcess.Failure.timedOut = error {
            let detail = process.standardError.split(whereSeparator: \.isNewline).last.map { ": \($0)" } ?? ""
            return DriverError.connectionFailed("SSH: ssh did not open the tunnel in time\(detail)")
        }
        guard case SupervisorProcess.Failure.exited(let status) = error else { return error }
        let reported = (try? String(contentsOfFile: files.presented, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return SystemSSHError.driverError(
            status: status, stderr: process.standardError, host: hop.host, port: hop.port,
            stored: hop.knownHosts.storedFingerprint(host: hop.host, port: hop.port), askpassPresented: reported)
    }
}

extension SSHKeepAlive {
    /// The interval and count every tunnel asks for: a server that has not
    /// answered for 45 seconds is taken to be gone.
    static let standard = SSHKeepAlive(interval: .seconds(15), maxMissed: 3)
}

extension SystemSSHConfig.HostKeyCheck {
    var pinnedFingerprint: String? {
        if case .pinnedFingerprint(let fingerprint) = self { return fingerprint }
        return nil
    }
}

/// The files of one connection, in a folder only this user can enter.
/// None holds a secret: the configuration, the server's public host key,
/// the user's public key and the two sockets.
struct SystemSSHFiles {
    let directory: String

    var agentSocket: String { path("a") }
    var forwardSocket: String { path("f") }
    /// The two sockets as ssh, ssh-agent and ssh-add name them, relative
    /// to this folder, their working folder.
    static let agentSocketName = "./a"
    static let forwardSocketName = "./f"
    var config: String { path("config") }
    var knownHosts: String { path("known_hosts") }
    var publicKey: String { path("id.pub") }
    /// The fingerprint ssh showed, written by the askpass program.
    var presented: String { path("presented") }

    /// `sun_path` holds 104 bytes on macOS (sys/un.h), the terminating zero
    /// included.
    static let socketPathLimit = 104

    /// Whether the app can connect to the forward socket by its full path.
    var forwardSocketFits: Bool { forwardSocket.utf8.count < Self.socketPathLimit }

    private func path(_ name: String) -> String { (directory as NSString).appendingPathComponent(name) }

    func write(_ text: String, to path: String) throws {
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw DriverError.connectionFailed("SSH: cannot write \(path): \(String(cString: strerror(errno)))")
        }
        defer { close(descriptor) }
        var text = text
        let written = text.withUTF8 { bytes in Darwin.write(descriptor, bytes.baseAddress, bytes.count) }
        guard written == text.utf8.count else {
            throw DriverError.connectionFailed("SSH: cannot write \(path)")
        }
    }
}

/// A running supervisor: its standard input, which ends it when closed,
/// and what it reports.
final class SupervisorProcess: @unchecked Sendable {
    enum Failure: Error {
        /// The supervisor exited with this status, as `waitpid` reports it.
        case exited(Int32)
        case timedOut
    }

    let pid: pid_t
    private let input: Int32
    private let log: SystemSSHProcessLog
    private let owner: ProcessIdentity?
    private let state = NIOLockedValueBox(State())
    private let ended = DisconnectSignal()
    private let outputRead = DispatchGroup()
    private let errorsRead = DispatchGroup()

    private struct State {
        var exitStatus: Int32?
        var standardError = Data()
        var standardOutput = Data()
        var recorded: [ProcessIdentity] = []
        var inputClosed = false
    }

    /// ssh's standard error is kept for the error a failed connect reports;
    /// a long run of messages keeps only its end.
    private static let standardErrorLimit = 64 * 1024

    private init(pid: pid_t, input: Int32, log: SystemSSHProcessLog) {
        self.pid = pid
        self.input = input
        self.log = log
        self.owner = ProcessIdentity.current()
    }

    /// Starts `executable` with `options`, in a session of its own and with
    /// only the variables it needs: a clean PATH, a shell, and the home and
    /// temporary folders, which in the sandbox are the container's.
    static func start(
        _ executable: URL, options: SupervisorOptions, log: SystemSSHProcessLog, directory: String? = nil
    ) throws -> SupervisorProcess {
        let input = try Spawn.pipe()
        let output = try Spawn.pipe()
        let errors = try Spawn.pipe()
        let environment = [
            "PATH": "/usr/bin:/bin", "SHELL": "/bin/sh", "HOME": NSHomeDirectory(),
            "TMPDIR": NSTemporaryDirectory(),
        ]
        let pid: pid_t
        do {
            pid = try Spawn.start(
                executable.path, arguments: [executable.path] + options.arguments, environment: environment,
                stdin: .descriptor(input.read), stdout: .descriptor(output.write), stderr: .descriptor(errors.write),
                newSession: true, directory: directory)
        } catch {
            for descriptor in [input.read, input.write, output.read, output.write, errors.read, errors.write] {
                close(descriptor)
            }
            throw DriverError.connectionFailed("SSH: \(error)")
        }
        close(input.read)
        close(output.write)
        close(errors.write)
        // A write to a supervisor that has already exited must fail with
        // EPIPE rather than end the app with SIGPIPE.
        _ = fcntl(input.write, F_SETNOSIGPIPE, 1)

        let process = SupervisorProcess(pid: pid, input: input.write, log: log)
        process.record(pid)
        process.read(output.read, until: process.outputRead) { process, data in process.received(output: data) }
        process.read(errors.read, until: process.errorsRead) { process, data in process.received(error: data) }
        let thread = Thread { process.reap() }
        thread.name = "berrydb-ssh-supervisor \(pid)"
        thread.start()
        return process
    }

    /// Writes the key frame. The input stays open: closing it ends the
    /// supervisor.
    func send(key: SecretBytes) {
        let header = KeyFrame.header(length: key.count)
        _ = header.withUnsafeBytes { writeAll($0) } && key.withUnsafeBytes { writeAll($0) }
    }

    /// Tells the supervisor ssh has signed in, so it ends the agent that
    /// holds the decrypted key (`KeyFrame.ready`).
    func sendReady() {
        _ = withUnsafeBytes(of: KeyFrame.ready) { writeAll($0) }
    }

    private func writeAll(_ bytes: UnsafeRawBufferPointer) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let written = Darwin.write(input, bytes.baseAddress! + offset, bytes.count - offset)
            if written > 0 {
                offset += written
            } else if written < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    var exitStatus: Int32? { state.withLockedValue { $0.exitStatus } }
    var standardError: String { state.withLockedValue { String(decoding: $0.standardError, as: UTF8.self) } }

    func onExit(_ handler: @escaping @Sendable () -> Void) { ended.observe(handler) }

    /// Polls until ssh has created its forward socket, the supervisor exits
    /// or `timeout` passes. ssh sets up `LocalForward` listeners in
    /// `ssh_init_forwarding()`, called from `ssh_session2()` only after
    /// `ssh_login()` has signed in (ssh.c of OpenSSH), so the socket's
    /// existence already proves sign-in. Nothing connects to it: a probe
    /// connection would make ssh open a channel to the target and drop it,
    /// which a database logs as a failed connection and MySQL counts toward
    /// `max_connect_errors`.
    ///
    /// `unix_listener()` in misc.c calls bind(), which creates the file, and
    /// listen() right after it; the socket must be seen on two polls in a
    /// row, so listen() has run before the first client connects.
    func waitUntilListening(onSocket path: String, timeout: Duration) async throws {
        let deadline = ContinuousClock.now + timeout
        var seen = false
        while true {
            if let status = exitStatus { throw Failure.exited(status) }
            if Self.isSocket(path) {
                if seen { return }
                seen = true
            }
            guard ContinuousClock.now < deadline else { throw Failure.timedOut }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private static func isSocket(_ path: String) -> Bool {
        var status = stat()
        return lstat(path, &status) == 0 && status.st_mode & S_IFMT == S_IFSOCK
    }

    /// Closes the supervisor's input, which makes it end ssh and the agent
    /// and exit, and waits for that. A supervisor still running after five
    /// seconds gets SIGTERM, and SIGKILL two seconds later. ssh and the
    /// agent are in a process group of their own, which the kernel hangs
    /// up once the supervisor's exit orphans it.
    ///
    /// The waits end on the exit or on a timer, never on cancellation: a
    /// connect the user cancels calls this from a cancelled task, where
    /// `Task.sleep` returns at once and the supervisor would be killed
    /// before it could end ssh and the agent and remove the agent's socket.
    func stop() async {
        let alreadyClosed = state.withLockedValue { state -> Bool in
            defer { state.inputClosed = true }
            return state.inputClosed
        }
        if !alreadyClosed { close(input) }
        for (wait, signal) in [(5000, SIGTERM), (2000, SIGKILL)] {
            if await waitForExit(milliseconds: wait) { return }
            let signalled = state.withLockedValue { state -> Bool in
                guard state.exitStatus == nil else { return false }
                kill(-pid, signal)
                return true
            }
            guard signalled else { break }
        }
        _ = await waitForExit(milliseconds: nil)
    }

    /// Whether the exit was recorded within `milliseconds`, or at all when
    /// nil.
    private func waitForExit(milliseconds: Int?) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let resumed = NIOLockedValueBox(false)
            let resume: @Sendable (Bool) -> Void = { exited in
                let first = resumed.withLockedValue { done -> Bool in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: exited) }
            }
            ended.observe { resume(true) }
            if let milliseconds {
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(milliseconds)) { resume(false) }
            }
        }
    }

    // MARK: Reading and reaping

    /// Reads `descriptor` on a thread of its own until end of file, which
    /// comes once every process holding the pipe's other end has exited.
    /// The supervisor alone holds its standard output; ssh and the agent
    /// share its standard error.
    private func read(
        _ descriptor: Int32, until done: DispatchGroup, _ handle: @escaping @Sendable (SupervisorProcess, Data) -> Void
    ) {
        done.enter()
        let thread = Thread { [self] in
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = Darwin.read(descriptor, &buffer, buffer.count)
                if count > 0 {
                    handle(self, Data(buffer[0..<count]))
                } else if count < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            close(descriptor)
            done.leave()
        }
        thread.name = "berrydb-ssh-supervisor output"
        thread.start()
    }

    private func received(output data: Data) {
        let reports = state.withLockedValue { state -> [ChildReport] in
            state.standardOutput += data
            guard let last = state.standardOutput.lastIndex(of: UInt8(ascii: "\n")) else { return [] }
            let complete = state.standardOutput[...last]
            state.standardOutput = Data(state.standardOutput[(last + 1)...])
            return String(decoding: complete, as: UTF8.self).split(separator: "\n").compactMap(ChildReport.init(line:))
        }
        for report in reports { record(report.pid) }
    }

    private func received(error data: Data) {
        state.withLockedValue { state in
            state.standardError += data
            if state.standardError.count > Self.standardErrorLimit {
                state.standardError = Data(state.standardError.suffix(Self.standardErrorLimit))
            }
        }
        tunnelTrace("ssh: \(String(decoding: data, as: UTF8.self))")
    }

    /// Adds `pid` to the process log, so a later launch can end it if this
    /// run cannot.
    private func record(_ pid: pid_t) {
        guard let owner, let identity = ProcessIdentity.of(pid: pid) else { return }
        state.withLockedValue { $0.recorded.append(identity) }
        log.add(identity, owner: owner)
    }

    /// Runs on its own thread: `waitpid` blocks until the supervisor exits.
    /// The supervisor ends its children before it exits, so they leave the
    /// log with it.
    ///
    /// The supervisor is reaped only together with recording its status,
    /// under the lock `stop` signals under. Until then it is a zombie, so
    /// its PID, which is also its process group ID, cannot be given to
    /// another process that `stop` would then signal.
    private func reap() {
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) < 0 && errno == EINTR {}
        // Every PID the supervisor reported is read before its survivors are
        // looked for.
        outputRead.wait()
        let recorded = state.withLockedValue { $0.recorded }
        // A supervisor killed with SIGKILL cannot end its children; the
        // kernel hangs up their process group when the supervisor's exit
        // orphans it (see `startSentinel` in the supervisor). Any child
        // still running here is ended as well: they are this run's own
        // processes, checked by start time and path, which this run may
        // signal.
        let survivors = recorded.filter { $0.pid != pid && $0.isRunning }
        for survivor in survivors { kill(survivor.pid, SIGTERM) }
        for _ in 0..<50 where survivors.contains(where: \.isRunning) { usleep(20_000) }
        for survivor in survivors where survivor.isRunning { kill(survivor.pid, SIGKILL) }
        // The exit is reported once ssh's last words are read, so the error
        // of a failed connect can quote them.
        _ = errorsRead.wait(timeout: .now() + 2)
        state.withLockedValue { state in
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            state.exitStatus = status
        }
        log.remove(recorded)
        ended.fire()
    }

    /// The input stays open until `stop` or release, never closed when the
    /// supervisor exits on its own: `send` could otherwise write the key to
    /// a descriptor number the process has since reused.
    deinit {
        if !state.withLockedValue({ $0.inputClosed }) { close(input) }
    }
}

final class SystemSSHTransport: SSHTransport {
    /// Where ssh listens for the channels it forwards.
    enum Endpoint: Equatable {
        case socket(String)
        case loopback(port: Int)
    }

    private let process: SupervisorProcess
    let endpoint: Endpoint
    private let directory: String

    init(process: SupervisorProcess, endpoint: Endpoint, directory: String) {
        self.process = process
        self.endpoint = endpoint
        self.directory = directory
    }

    var isConnected: Bool { process.exitStatus == nil }

    /// Fires when the supervisor exits, which it does when ssh exits: the
    /// server or the network ending the connection, missed keepalives, or
    /// `close()`.
    func onDisconnect(_ handler: @escaping @Sendable () -> Void) {
        process.onExit(handler)
    }

    func openChannel(initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>) async throws {
        let bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .channelInitializer(initializer)
        switch endpoint {
        case .socket(let path):
            _ = try await bootstrap.connect(unixDomainSocketPath: path).get()
        case .loopback(let port):
            _ = try await bootstrap.connect(host: "127.0.0.1", port: port).get()
        }
    }

    func close() async {
        await process.stop()
        try? FileManager.default.removeItem(atPath: directory)
    }
}

/// The `DriverError` for a supervisor that exited before ssh was ready,
/// read from its exit status and ssh's standard error.
enum SystemSSHError {
    /// `askpassPresented` is the fingerprint the askpass program saw, for
    /// a host checked by fingerprint, where ssh itself prints none.
    static func driverError(
        status: Int32, stderr: String, host: String, port: Int, stored: String?, askpassPresented: String?
    ) -> DriverError {
        if stderr.contains("Host key verification failed.") {
            if let stored, let presented = presentedFingerprint(in: stderr) ?? askpassPresented, presented != stored {
                return .sshHostKeyChanged(host: host, port: port, stored: stored, presented: presented)
            }
            return .connectionFailed("SSH: host key verification failed for \(host):\(port)")
        }
        let prefix = SystemSSHEngine.executableName + ": "
        let lines = stderr.split(whereSeparator: \.isNewline)
            .map { $0.hasPrefix(prefix) ? $0.dropFirst(prefix.count) : $0 }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if let last = lines.last { return .connectionFailed("SSH: \(last)") }
        let exit = status & 0x7f == 0 ? "status \((status >> 8) & 0xff)" : "signal \(status & 0x7f)"
        return .connectionFailed("SSH: ssh exited with \(exit)")
    }

    /// The fingerprint in ssh's changed-key warning, which ends with "The
    /// fingerprint for the RSA key sent by the remote host is" and the
    /// fingerprint on the next line, followed by a full stop (OpenSSH
    /// 10.6p1, `warn_changed_key()` in sshconnect.c). Only that one line is
    /// read, and only a SHA-256 fingerprint is taken.
    static func presentedFingerprint(in stderr: String) -> String? {
        let lines = stderr.split(whereSeparator: \.isNewline)
        guard let index = lines.firstIndex(where: {
            $0.hasPrefix("The fingerprint for the ") && $0.hasSuffix(" key sent by the remote host is")
        }), index + 1 < lines.count else { return nil }
        var candidate = lines[index + 1]
        if candidate.hasSuffix(".") { candidate = candidate.dropLast() }
        return Askpass.isSHA256Fingerprint(candidate) ? String(candidate) : nil
    }
}
