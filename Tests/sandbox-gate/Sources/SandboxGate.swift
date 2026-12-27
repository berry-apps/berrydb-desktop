import BerryDriverKit
import BerryTunnel
import Darwin
import Foundation

/// A test tool that never ships: it opens one SSH tunnel with BerryTunnel
/// from inside the App Sandbox, the way the app does, and keeps it open
/// until its standard input sends a line or ends, so
/// `scripts/sandbox-gate.sh` can inspect the processes and files of the
/// tunnel meanwhile. `Tests/sandbox-gate/README.md` says how it is
/// bundled, signed and run.
///
/// Each line it prints on standard output is a word followed by
/// `key=value` fields; the script reads nothing else. Secrets never reach
/// the command line: a key is read from a path such as `/dev/fd/3`, a
/// passphrase from a descriptor.
@main
enum SandboxGate {
    static func main() async {
        var arguments = Array(CommandLine.arguments.dropFirst())
        let command = arguments.isEmpty ? "" : arguments.removeFirst()
        switch command {
        case "connect":
            do {
                exit(await connect(try Options(arguments)))
            } catch {
                fail("\(error)")
            }
        case "probe-agent" where arguments.count == 1:
            exit(probeAgent(path: arguments[0]))
        case "greet" where arguments.count == 1:
            say("greeting=\(Int(arguments[0]).flatMap(greeting) ?? "none")")
            exit(0)
        case "reset" where arguments.isEmpty:
            reset()
        case "read-outside" where arguments.count == 1:
            readOutside(path: arguments[0])
        default:
            fail(
                "usage: connect --host H --port P --user U --key PATH [--passphrase-fd N] "
                    + "[--jump HOST:PORT:USER:KEY[:PASSPHRASE_FD]]... --target HOST:PORT [--known-hosts NAME] "
                    + "[--scan-fd N] [--tarpit] | probe-agent SOCKET | greet PORT | reset | read-outside PATH")
        }
    }

    static func say(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("sandbox-gate: \(message)\n".utf8))
        exit(64)
    }

    /// Opens the tunnel, reads the target's greeting through it, and holds
    /// it open until standard input sends a line or ends. Returns the exit
    /// status: 0 when the tunnel opened, 2 when it did not.
    static func connect(_ given: Options) async -> Int32 {
        say("started pid=\(getpid()) home=\(NSHomeDirectory())")
        var options = given
        options.copyKeys()
        var tarpit: Tarpit?
        var probe: Task<Void, Never>?
        if options.tarpit {
            guard let listener = Tarpit() else { fail("cannot listen for the tarpit") }
            tarpit = listener
            probe = Task.detached { await probeFirstAgentSocket(thenRelease: listener) }
        }

        let tunnel: SSHTunnel
        do {
            tunnel = try await SSHTunnel.open(
                options.config(tarpitPort: tarpit?.port), targetHost: options.target.host,
                targetPort: options.target.port, knownHosts: KnownHostsStore(fileURL: options.knownHostsURL))
        } catch {
            options.removeKeys()
            if let probe { await probe.value }
            say("failed error=\(String(describing: error).replacingOccurrences(of: "\n", with: " "))")
            return 2
        }
        options.removeKeys()
        if tarpit != nil {
            say("failed error=the tarpit connect opened a tunnel")
            await tunnel.close()
            return 2
        }

        say("connected port=\(tunnel.localPort) greeting=\(greeting(port: tunnel.localPort) ?? "none")")
        await useToolPort(of: tunnel)
        reportConnectionFolders()
        if let patterns = options.scanPatterns { scanContainer(for: patterns) }
        say("ready")
        _ = readLine()
        await tunnel.close()
        say("closed")
        return 0
    }

    /// Reads the greeting again from a process this one starts, as the app has
    /// psql and pg_restore use a tunnel, and prints whether the port was for
    /// that process only. The process is a copy of this program that is signed
    /// as psql is.
    static func useToolPort(of tunnel: SSHTunnel) async {
        let process = Process()
        let output = Pipe()
        process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/sandbox-gate-tool")
        process.standardOutput = output
        do {
            let port = try tunnel.openToolPort()
            defer { port.close() }
            process.arguments = ["greet", "\(port.port)"]
            let isForToolOnly = await port.prepare()
            try process.run()
            port.admit(process.processIdentifier)
            let reply = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let text = String(decoding: reply, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            say("tool only=\(isForToolOnly) \(text)")
        } catch {
            say("tool only=unknown greeting=none error=\(error)")
        }
    }

    /// Empties what earlier runs left in the container: the known hosts
    /// stores, BerryTunnel's ssh process log and the connection folders.
    /// The gate does this itself because the script may not: on macOS 27.3
    /// the system policy denied a non-interactive shell reading the
    /// container ("System Policy: ls(...) deny(1) file-read-data" in the
    /// log, "Operation not permitted" from `ls` and `rm`).
    static func reset() -> Never {
        let manager = FileManager.default
        try? manager.removeItem(at: Options.storeFolder)
        let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? manager.removeItem(at: support.appendingPathComponent("BerryDB", isDirectory: true))
        let base = NSTemporaryDirectory()
        for folder in (try? manager.contentsOfDirectory(atPath: base)) ?? [] where folder.hasPrefix("bs-") {
            try? manager.removeItem(atPath: (base as NSString).appendingPathComponent(folder))
        }
        say("reset")
        exit(0)
    }

    /// Tries to read `path`, a file outside the container, which the
    /// sandbox must deny. The script looks for the denial in the log, which
    /// shows that its search for denials can find one.
    static func readOutside(path: String) -> Never {
        let descriptor = open(path, O_RDONLY)
        if descriptor >= 0 {
            close(descriptor)
            say("read-outside result=allowed")
        } else {
            say("read-outside result=denied errno=\(errno)")
        }
        exit(0)
    }

    /// Prints the entries of each connection folder of the system ssh
    /// engine, an `s:` in front of a socket.
    static func reportConnectionFolders() {
        let base = NSTemporaryDirectory()
        for folder in ((try? FileManager.default.contentsOfDirectory(atPath: base)) ?? []).sorted()
        where folder.hasPrefix("bs-") {
            let path = (base as NSString).appendingPathComponent(folder)
            let entries = ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted().map { name in
                var status = stat()
                let isSocket = lstat(path + "/" + name, &status) == 0 && status.st_mode & S_IFMT == S_IFSOCK
                return isSocket ? "s:" + name : name
            }
            say("folder name=\(folder) entries=\(entries.joined(separator: ","))")
        }
    }

    /// Reads every regular file of the container and prints each one read,
    /// then the files holding any of `patterns`. Symbolic links, such as
    /// the container's links to the home folder's Desktop, are not
    /// followed.
    static func scanContainer(for patterns: [Data]) {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        guard let walk = FileManager.default.enumerator(
            at: home, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [])
        else {
            say("scan files=0 matches=unreadable")
            return
        }
        var files = 0
        var matches: [String] = []
        for case let url as URL in walk {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true, (values?.fileSize ?? 0) <= 64 << 20 else { continue }
            let relative = String(url.path.dropFirst(home.path.count))
            guard let contents = try? Data(contentsOf: url) else {
                say("scanned path=\(relative) unreadable")
                continue
            }
            files += 1
            say("scanned path=\(relative) bytes=\(contents.count)")
            if patterns.contains(where: { contents.range(of: $0) != nil }) { matches.append(relative) }
        }
        say("scan files=\(files) matches=\(matches.isEmpty ? "none" : matches.joined(separator: ","))")
    }

    /// The first line the target sends through the tunnel, nil when none
    /// comes within ten seconds. An SSH server greets first, which is why
    /// the gate forwards to one.
    static func greeting(port: Int) -> String? {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard connected else { return nil }
        var line: [UInt8] = []
        var byte: UInt8 = 0
        while line.count < 255, read(descriptor, &byte, 1) == 1, byte != UInt8(ascii: "\n") {
            if byte != UInt8(ascii: "\r") { line.append(byte) }
        }
        return line.isEmpty ? nil : String(decoding: line, as: UTF8.self)
    }

    /// Waits up to 30 seconds for the agent socket of the first server of a
    /// connect, `a0` in a `bs-` folder of this process's temporary folder,
    /// prints its path, and connects to it from another process: this
    /// executable run as `probe-agent`, a process that is neither Apple's
    /// ssh nor in the process group of the tunnel's ssh. Then waits for a
    /// line on standard input, which the script sends once its own probe is
    /// done, and releases `tarpit`, which ends the connect.
    static func probeFirstAgentSocket(thenRelease tarpit: Tarpit) async {
        defer { tarpit.release() }
        let deadline = ContinuousClock.now + .seconds(30)
        var socketPath: String?
        while socketPath == nil, ContinuousClock.now < deadline {
            socketPath = firstAgentSocket()
            if socketPath == nil { try? await Task.sleep(for: .milliseconds(20)) }
        }
        guard let socketPath else {
            say("agent-socket path=none")
            return
        }
        say("agent-socket path=\(socketPath)")
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["probe-agent", socketPath]
        let output = Pipe()
        process.standardOutput = output
        do {
            try process.run()
        } catch {
            say("probe-agent result=not-started error=\(error)")
            return
        }
        let reply = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: reply, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        say("probe-agent pid=\(process.processIdentifier) \(text)")
        _ = readLine()
    }

    static func firstAgentSocket() -> String? {
        let base = NSTemporaryDirectory()
        let folders = (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? []
        for folder in folders.sorted() where folder.hasPrefix("bs-") {
            let path = (base as NSString).appendingPathComponent(folder) + "/a0"
            var status = stat()
            if lstat(path, &status) == 0, status.st_mode & S_IFMT == S_IFSOCK { return path }
        }
        return nil
    }

    /// Connects to the agent socket at `path`, asks for its identities
    /// (`SSH_AGENTC_REQUEST_IDENTITIES`, message 11 of
    /// draft-ietf-sshm-ssh-agent) and prints how the agent answered.
    /// `refused` is an end of file without a byte, how the agent closes a
    /// connection that fails its peer check.
    static func probeAgent(path: String) -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return report("result=no-socket errno=\(errno)", status: 3) }
        defer { close(descriptor) }
        // The agent closes a refused connection at once. Without
        // SO_NOSIGPIPE the request written after that close raises SIGPIPE,
        // which ends this process before it reports the refusal. Set before
        // connect: once the agent has closed, setsockopt(2) fails with
        // EINVAL (observed on macOS 27.3).
        var on: Int32 = 1
        guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            return report("result=no-socket detail=SO_NOSIGPIPE errno=\(errno)", status: 3)
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            return report("result=path-too-long", status: 3)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in bytes.enumerated() { raw[index] = byte }
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard connected else { return report("result=connect-failed errno=\(errno)", status: 3) }
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let request: [UInt8] = [0, 0, 0, 1, 11]
        guard write(descriptor, request, request.count) == request.count else {
            return report("result=refused detail=write-failed errno=\(errno)", status: 0)
        }
        var buffer = [UInt8](repeating: 0, count: 1024)
        let count = read(descriptor, &buffer, buffer.count)
        if count == 0 { return report("result=refused detail=end-of-file", status: 0) }
        if count < 0, errno == ECONNRESET { return report("result=refused detail=reset", status: 0) }
        if count < 0 { return report("result=no-answer errno=\(errno)", status: 2) }
        return report("result=answered bytes=\(count)", status: 1)
    }

    static func report(_ text: String, status: Int32) -> Int32 {
        say(text)
        return status
    }
}

/// The command line of `connect`.
struct Options {
    struct Server {
        var host: String
        var port: Int
        var user: String
        var key: String
        var passphrase: String?
        var passphraseDescriptor: Int32?
    }

    struct UsageError: Error, CustomStringConvertible {
        let description: String
    }

    var server = Server(host: "", port: 22, user: "", key: "")
    var jumps: [Server] = []
    var target = (host: "", port: 0)
    var knownHostsName = "known_hosts"
    /// Byte strings, one per line of the descriptor `--scan-fd` names, that
    /// no file of the container may hold while the tunnel is open.
    var scanPatterns: [Data]?
    /// Connects to a listener of this process that never answers instead
    /// of `--host`, and probes the agent socket meanwhile.
    var tarpit = false

    init(_ arguments: [String]) throws {
        var remaining = arguments[...]
        func value(_ flag: String) throws -> String {
            guard let next = remaining.popFirst() else { throw UsageError(description: "\(flag) needs a value") }
            return next
        }
        while let flag = remaining.popFirst() {
            switch flag {
            case "--host": server.host = try value(flag)
            case "--port": server.port = try Self.number(try value(flag), flag)
            case "--user": server.user = try value(flag)
            case "--key": server.key = try value(flag)
            case "--passphrase-fd": server.passphraseDescriptor = Int32(try Self.number(try value(flag), flag))
            case "--jump": jumps.append(try Self.jump(try value(flag)))
            case "--target":
                let parts = try value(flag).split(separator: ":", omittingEmptySubsequences: false)
                guard parts.count == 2 else { throw UsageError(description: "--target is HOST:PORT") }
                target = (String(parts[0]), try Self.number(String(parts[1]), flag))
            case "--known-hosts": knownHostsName = try value(flag)
            case "--scan-fd":
                let text = try Self.readSecret(Int32(try Self.number(try value(flag), flag)))
                scanPatterns = text.split(separator: "\n").filter { !$0.isEmpty }.map { Data($0.utf8) }
            case "--tarpit": tarpit = true
            default: throw UsageError(description: "unknown option \(flag)")
            }
        }
        guard !server.host.isEmpty || tarpit, !server.user.isEmpty, !server.key.isEmpty, !target.host.isEmpty,
              !knownHostsName.contains("/")
        else { throw UsageError(description: "--host, --user, --key and --target are required") }
        server.passphrase = try server.passphraseDescriptor.map(Self.readSecret)
        for index in jumps.indices {
            jumps[index].passphrase = try jumps[index].passphraseDescriptor.map(Self.readSecret)
        }
    }

    static func number(_ text: String, _ flag: String) throws -> Int {
        guard let number = Int(text), number > 0 else { throw UsageError(description: "\(flag) needs a number") }
        return number
    }

    static func jump(_ text: String) throws -> Server {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4 || parts.count == 5 else {
            throw UsageError(description: "--jump is HOST:PORT:USER:KEY[:PASSPHRASE_FD]")
        }
        return Server(
            host: parts[0], port: try number(parts[1], "--jump"), user: parts[2], key: parts[3],
            passphraseDescriptor: parts.count == 5 ? Int32(try number(parts[4], "--jump")) : nil)
    }

    /// Everything readable on `descriptor`, without one trailing newline.
    static func readSecret(_ descriptor: Int32) throws -> String {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 256)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw UsageError(description: "cannot read descriptor \(descriptor)") }
            if count == 0 { break }
            data.append(contentsOf: buffer[0..<count])
        }
        close(descriptor)
        var text = String(decoding: data, as: UTF8.self)
        if text.hasSuffix("\n") { text.removeLast() }
        return text
    }

    /// Where the known hosts stores are kept: the container's Application
    /// Support folder, which `reset` empties.
    static var storeFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("sandbox-gate", isDirectory: true)
    }

    var knownHostsURL: URL {
        try? FileManager.default.createDirectory(at: Self.storeFolder, withIntermediateDirectories: true)
        return Self.storeFolder.appendingPathComponent(knownHostsName)
    }

    func config(tarpitPort: Int?) -> SSHConfig {
        SSHConfig(
            host: tarpitPort == nil ? server.host : "127.0.0.1", port: tarpitPort ?? server.port,
            username: server.user, privateKeyPath: server.key, keyPassphrase: server.passphrase,
            jumpHosts: jumps.map {
                SSHJumpHost(
                    host: $0.host, port: $0.port, username: $0.user, privateKeyPath: $0.key,
                    keyPassphrase: $0.passphrase)
            }, acceptsNewHostKeys: true)
    }

    /// Copies each key given as `/dev/fd/N` to a file in the container and
    /// closes the descriptor. A connect to a new server signs in twice and
    /// reads the key each time, and a second read of `/dev/fd/N` starts where
    /// the first one ended. `reset` removes what a killed gate leaves.
    mutating func copyKeys() {
        server.key = Self.copy(of: server.key)
        for index in jumps.indices { jumps[index].key = Self.copy(of: jumps[index].key) }
    }

    private static func copy(of key: String) -> String {
        guard key.hasPrefix("/dev/fd/"), let descriptor = Int32(key.dropFirst("/dev/fd/".count)) else { return key }
        let bytes = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).readDataToEndOfFile()
        close(descriptor)
        let file = storeFolder.appendingPathComponent("key-\(descriptor)").path
        try? FileManager.default.createDirectory(at: storeFolder, withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: file, contents: bytes, attributes: [.posixPermissions: 0o600])
        else { SandboxGate.fail("cannot copy the key of descriptor \(descriptor)") }
        return file
    }

    /// Removes the copies, so that the scan of the container finds no key.
    func removeKeys() {
        for key in [server.key] + jumps.map(\.key) where key.hasPrefix(Self.storeFolder.path) {
            try? FileManager.default.removeItem(atPath: key)
        }
    }
}

/// A listener on 127.0.0.1 that accepts connections and never answers, so a
/// connect to it waits in ssh's key exchange with the agent socket bound,
/// until `release` closes everything.
final class Tarpit: @unchecked Sendable {
    let port: Int
    private let listener: Int32
    private let lock = NSLock()
    private var accepted: [Int32] = []
    private var released = false

    init?() {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { return nil }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let listening = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, length) == 0 && getsockname(listener, $0, &length) == 0
            }
        } && listen(listener, 8) == 0
        guard listening else {
            close(listener)
            return nil
        }
        self.listener = listener
        port = Int(UInt16(bigEndian: address.sin_port))
        let thread = Thread { [self] in acceptUntilReleased() }
        thread.start()
    }

    private func acceptUntilReleased() {
        while true {
            let connection = accept(listener, nil, nil)
            if connection < 0 { return }
            let keep = lock.withLock { () -> Bool in
                if !released { accepted.append(connection) }
                return !released
            }
            if !keep { close(connection) }
        }
    }

    func release() {
        let connections = lock.withLock { () -> [Int32]? in
            guard !released else { return nil }
            released = true
            defer { accepted = [] }
            return accepted
        }
        guard let connections else { return }
        shutdown(listener, SHUT_RDWR)
        close(listener)
        for connection in connections { close(connection) }
    }
}
