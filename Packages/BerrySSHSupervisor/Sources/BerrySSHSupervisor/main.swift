import BerrySSHSupervisorCore
import Darwin

// The helper BerryTunnel starts for a tunnel on the system SSH engine. Two
// roles share the executable:
//
// - `supervise`: started by the app. It runs ssh-agent, loads the keys the
//   app sends on standard input into it with ssh-add, runs ssh, ends the
//   agent when the app reports ssh signed in, and ends what is left when
//   the app goes away. ssh's standard error is this process's, which the
//   app reads. Through jump hosts, ssh starts one more ssh for each of them
//   (`ProxyJump`) by the bare name `ssh`, which the PATH set below resolves
//   to /usr/bin/ssh. Each inherits ssh's environment, working folder,
//   standard error and process group.
// - the askpass program: started by ssh, with the prompt as its only
//   argument and `BERRYDB_SSH_ROLE=askpass` in the environment the
//   supervisor gave ssh.

private let name = "berrydb-ssh-supervisor"

private func complain(_ message: String) {
    let line = "\(name): \(message)\n"
    _ = line.withCString { write(2, $0, strlen($0)) }
}

private func writeAll(_ descriptor: Int32, _ bytes: UnsafeRawBufferPointer) -> Bool {
    var offset = 0
    while offset < bytes.count {
        let written = write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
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

private func writeString(_ descriptor: Int32, _ text: String) {
    var text = text
    _ = text.withUTF8 { writeAll(descriptor, UnsafeRawBufferPointer($0)) }
}

// MARK: - Askpass

private func runAskpass(environment: [String: String]) -> Never {
    let prompt = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ""
    guard let hosts = environment[AskpassEnvironment.hosts].flatMap(AskpassHost.decode) else { exit(1) }
    let (reply, presented) = Askpass.reply(to: prompt, hosts: hosts)
    if let presented, let folder = environment[AskpassEnvironment.report] {
        let report = folder + "/" + Askpass.reportFileName(alias: presented.alias)
        let descriptor = open(report, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if descriptor >= 0 {
            writeString(descriptor, presented.fingerprint + "\n")
            close(descriptor)
        }
    }
    switch reply {
    case .answer(let text):
        writeString(1, text + "\n")
        exit(0)
    case .refuse:
        exit(1)
    }
}

// MARK: - Supervisor

/// The processes the supervisor started and has not reaped.
private struct Children {
    var sentinel: pid_t?
    var agent: pid_t?
    var sshAdd: pid_t?
    var ssh: pid_t?

    /// Every child but the sentinel, which `finish` ends last.
    var all: [pid_t] { [ssh, sshAdd, agent].compactMap { $0 } }
}

private enum Event {
    case parentGone
    case exited(pid_t, status: Int32)
    /// The app wrote `KeyFrame.ready`: ssh has signed in.
    case ready
    case timeout
}

private final class Supervisor {
    let options: SupervisorOptions
    let parent: pid_t
    let queue: Int32
    var children = Children()
    var environment: [String: String]

    init(options: SupervisorOptions, environment: [String: String]) {
        self.options = options
        self.parent = getppid()
        self.queue = kqueue()
        // ssh, ssh-agent and ssh-add get the variables they need and none
        // of the app's: a clean PATH, a shell, and the home and temporary
        // folders of the sandbox container the app passed on.
        var clean = ["PATH": "/usr/bin:/bin", "SHELL": "/bin/sh"]
        for key in ["HOME", "TMPDIR"] { clean[key] = environment[key] }
        self.environment = clean
    }

    func run() -> Never {
        // A parent that is already gone has been replaced by launchd.
        guard queue >= 0, parent > 1 else { exit(SupervisorExit.setupFailed) }
        signal(SIGPIPE, SIG_IGN)
        for number in [SIGTERM, SIGINT, SIGHUP] {
            signal(number, SIG_IGN)
            var change = kevent(
                ident: UInt(number), filter: Int16(EVFILT_SIGNAL), flags: UInt16(EV_ADD), fflags: 0, data: 0,
                udata: nil)
            _ = kevent(queue, &change, 1, nil, 0, nil)
        }
        guard watchExit(of: parent) else { exit(0) }

        var keys: [UnsafeMutableRawBufferPointer] = []
        for _ in 0..<options.keyCount {
            guard let key = readKey() else {
                keys.forEach(wipe)
                complain("the private key did not arrive")
                exit(SupervisorExit.setupFailed)
            }
            keys.append(key)
        }
        var standardInput = kevent(
            ident: 0, filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: nil)
        _ = kevent(queue, &standardInput, 1, nil, 0, nil)

        startSentinel()
        startAgent()
        for (index, key) in keys.enumerated() {
            loadKey(key, remaining: Array(keys[(index + 1)...]))
        }
        startSSH()

        while true {
            switch nextEvent(timeout: nil) {
            case .parentGone:
                finish(status: 0)
            case .exited(let pid, let status):
                if pid == children.sentinel { sentinelEnded() }
                if pid == children.ssh {
                    children.ssh = nil
                    finish(status: exitStatus(status))
                }
                if pid == children.agent {
                    children.agent = nil
                    complain("ssh-agent ended")
                    finish(status: SupervisorExit.setupFailed)
                }
            case .ready:
                endAgent()
            case .timeout:
                continue
            }
        }
    }

    /// Ends the agent once ssh has signed in. ssh asks it for one signature
    /// at sign-in and never again on the same connection (`ForwardAgent
    /// no`; `pubkey_cleanup()` in sshconnect2.c of OpenSSH closes its
    /// connection to the agent after authentication), and while the agent
    /// runs, any process of this user that reaches its socket can get
    /// signatures from the key: ssh-agent checks only the peer's user ID.
    /// From here on the agent's exit is no longer an error.
    func endAgent() {
        guard let agent = children.agent else { return }
        children.agent = nil
        kill(agent, SIGTERM)
        var status: Int32 = 0
        var reaped = false
        for _ in 0..<100 {
            if waitpid(agent, &status, WNOHANG) == agent {
                reaped = true
                break
            }
            usleep(20_000)
        }
        if !reaped {
            kill(agent, SIGKILL)
            waitpid(agent, &status, 0)
        }
        unlink(options.agentSocketPath)
    }

    /// Reads the key frame. The bytes live in memory this function
    /// allocates, so `loadKey` can overwrite them once ssh-add has them.
    func readKey() -> UnsafeMutableRawBufferPointer? {
        let header = UnsafeMutableRawBufferPointer.allocate(byteCount: 4, alignment: 1)
        defer { header.deallocate() }
        guard readExactly(header), let length = KeyFrame.length(header: Array(header)) else { return nil }
        let key = UnsafeMutableRawBufferPointer.allocate(byteCount: length, alignment: 1)
        guard readExactly(key) else {
            wipe(key)
            return nil
        }
        return key
    }

    func readExactly(_ buffer: UnsafeMutableRawBufferPointer) -> Bool {
        var offset = 0
        while offset < buffer.count {
            let count = read(0, buffer.baseAddress! + offset, buffer.count - offset)
            if count > 0 {
                offset += count
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    func wipe(_ buffer: UnsafeMutableRawBufferPointer) {
        _ = memset_s(buffer.baseAddress!, buffer.count, 0, buffer.count)
        buffer.deallocate()
    }

    func start(
        _ path: String, _ arguments: [String], environment: [String: String], stdin: Spawn.Stream,
        stderr: Spawn.Stream = .inherit
    ) -> pid_t {
        do {
            let pid = try Spawn.start(
                path, arguments: arguments, environment: environment, stdin: stdin, stdout: .devNull,
                stderr: stderr, newSession: false, processGroup: children.sentinel ?? 0)
            _ = watchExit(of: pid)
            return pid
        } catch {
            complain("\(error)")
            finish(status: SupervisorExit.setupFailed)
        }
    }

    /// A stopped process that leads the process group ssh, ssh-agent and
    /// ssh-add run in.
    ///
    /// Nothing else ends them when this supervisor is killed with SIGKILL,
    /// alone or together with the app, and in the App Sandbox a later
    /// launch of the app cannot: kill(2) on a process an earlier run
    /// started returns EPERM. The kernel can. When a process exit orphans
    /// a process group that has a stopped member, every member gets SIGHUP
    /// and then SIGCONT (POSIX `_exit()`, "Consequences of Process
    /// Termination"; `orphanpg()` in XNU). The group is orphaned when this
    /// supervisor, the parent of its members, goes, as launchd, which
    /// inherits them, is in another session. ssh and ssh-agent end on
    /// SIGHUP. Observed on macOS 27.3 with a sandboxed, ad-hoc signed probe:
    /// the group's processes ended when their parent was killed, and kept
    /// running without the stopped member. A controlling terminal, whose
    /// loss would also send SIGHUP, is not available there: TIOCSCTTY
    /// returns EPERM in the sandbox.
    func startSentinel() {
        do {
            let pid = try Spawn.start(
                "/bin/sleep", arguments: ["sleep", "2147483647"], environment: environment, stdin: .devNull,
                stdout: .devNull, stderr: .devNull, newSession: false, processGroup: 0)
            children.sentinel = pid
            kill(pid, SIGSTOP)
            var status: Int32 = 0
            while waitpid(pid, &status, WUNTRACED) < 0 && errno == EINTR {}
            guard status & 0xff == 0x7f else {
                children.sentinel = nil
                complain("the process group's stopped member did not stop")
                finish(status: SupervisorExit.setupFailed)
            }
            _ = watchExit(of: pid)
            report(.init(role: .sentinel, pid: pid))
        } catch {
            complain("\(error)")
            finish(status: SupervisorExit.setupFailed)
        }
    }

    /// Without the stopped member nothing would end ssh and the agent
    /// should this supervisor be killed, so the tunnel ends instead.
    func sentinelEnded() -> Never {
        children.sentinel = nil
        complain("the process group's stopped member ended")
        finish(status: SupervisorExit.setupFailed)
    }

    /// ssh-agent in the foreground (`-D`), so it stays this process's
    /// child. Its socket is in the app's container; ssh-agent removes it
    /// when it ends on a signal, and `finish` removes it in any case. Its
    /// standard error is dropped: the last line the app reads from a failed
    /// connect must be ssh's, not the agent's "exiting on signal 15" as
    /// `finish` stops it, and an agent that cannot start is reported below.
    func startAgent() {
        unlink(options.agentSocketPath)
        let pid = start(
            options.sshAgentPath, ["ssh-agent", "-D", "-a", options.agentSocketPath], environment: environment,
            stdin: .devNull, stderr: .devNull)
        children.agent = pid
        report(.init(role: .agent, pid: pid))

        // The socket exists once ssh-agent listens on it.
        for _ in 0..<500 {
            var status = stat()
            if lstat(options.agentSocketPath, &status) == 0, status.st_mode & S_IFMT == S_IFSOCK { return }
            handleWhileStarting(nextEvent(timeout: 0.02))
        }
        complain("ssh-agent did not open \(options.agentSocketPath)")
        finish(status: SupervisorExit.setupFailed)
    }

    /// ssh-add reads the key from a pipe (`ssh-add -`), never from a file;
    /// the key's own buffer is overwritten as soon as the pipe has it.
    /// `remaining` are the keys still to load, overwritten too should this
    /// one fail and end the supervisor.
    func loadKey(_ key: UnsafeMutableRawBufferPointer, remaining: [UnsafeMutableRawBufferPointer]) {
        let pipe: (read: Int32, write: Int32)
        do {
            pipe = try Spawn.pipe()
        } catch {
            wipe(key)
            remaining.forEach(wipe)
            complain("\(error)")
            finish(status: SupervisorExit.setupFailed)
        }
        var environment = environment
        environment["SSH_AUTH_SOCK"] = options.agentSocketPath
        let pid = start(
            options.sshAddPath, ["ssh-add", "-q", "-t", String(options.keyLifetimeSeconds), "-"],
            environment: environment, stdin: .descriptor(pipe.read))
        children.sshAdd = pid
        close(pipe.read)
        let written = writeAll(pipe.write, UnsafeRawBufferPointer(key))
        wipe(key)
        close(pipe.write)
        if !written { complain("could not pass the key to ssh-add") }

        while children.sshAdd != nil {
            switch nextEvent(timeout: nil) {
            case .exited(let exited, let status) where exited == pid:
                children.sshAdd = nil
                guard written, status == 0 else {
                    remaining.forEach(wipe)
                    complain("ssh-add could not load the key")
                    finish(status: SupervisorExit.setupFailed)
                }
            case let event:
                handleWhileStarting(event)
            }
        }
    }

    func startSSH() {
        var environment = environment
        if let askpass = options.askpass {
            environment["SSH_ASKPASS"] = executablePath()
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            environment[AskpassEnvironment.role] = AskpassEnvironment.roleValue
            environment[AskpassEnvironment.hosts] = AskpassHost.encode(askpass.hosts)
            environment[AskpassEnvironment.report] = askpass.reportDirectory
        }
        let pid = start(
            options.sshPath, ["ssh", "-N", "-F", options.configPath, options.alias], environment: environment,
            stdin: .devNull)
        children.ssh = pid
        report(.init(role: .ssh, pid: pid))
    }

    func handleWhileStarting(_ event: Event) {
        switch event {
        case .parentGone:
            finish(status: 0)
        case .exited(let pid, _):
            if pid == children.sentinel { sentinelEnded() }
            if pid == children.agent {
                children.agent = nil
                complain("ssh-agent ended")
                finish(status: SupervisorExit.setupFailed)
            }
        case .ready, .timeout:
            // The app writes the ready byte only after ssh has signed in,
            // which is after this setup.
            break
        }
    }

    func report(_ child: ChildReport) {
        writeString(1, child.line)
    }

    /// Watches `pid` for its exit. A process that is already gone, or a
    /// child that has already exited, cannot be watched (ESRCH).
    @discardableResult
    func watchExit(of pid: pid_t) -> Bool {
        var change = kevent(
            ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT), fflags: NOTE_EXIT,
            data: 0, udata: nil)
        return kevent(queue, &change, 1, nil, 0, nil) == 0
    }

    /// The next event, reaping a child that exited. Children are also
    /// polled with `waitpid`, since one that exited before `watchExit` ran
    /// sends no event.
    func nextEvent(timeout: Double?) -> Event {
        for pid in children.all + [children.sentinel].compactMap({ $0 }) {
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) == pid { return .exited(pid, status: status) }
        }
        var event = kevent()
        var limit = timespec(tv_sec: Int(timeout ?? 1), tv_nsec: Int(((timeout ?? 1).truncatingRemainder(dividingBy: 1)) * 1e9))
        let count = kevent(queue, nil, 0, &event, 1, &limit)
        guard count > 0 else { return .timeout }
        switch Int32(event.filter) {
        case EVFILT_SIGNAL:
            return .parentGone
        case EVFILT_READ:
            if event.flags & UInt16(EV_EOF) != 0 && event.data == 0 { return .parentGone }
            var received = [UInt8](repeating: 0, count: 256)
            let count = read(0, &received, received.count)
            return count > 0 && received[..<count].contains(KeyFrame.ready) ? .ready : .timeout
        case EVFILT_PROC:
            let pid = pid_t(event.ident)
            if pid == parent { return .parentGone }
            var status: Int32 = 0
            if waitpid(pid, &status, 0) == pid { return .exited(pid, status: status) }
            return .timeout
        default:
            return .timeout
        }
    }

    /// Ends every child, ssh first, then exits with `status`. A child that
    /// has not ended two seconds after SIGTERM is killed. The sentinel goes
    /// last, so the others can still be hung up should this process be
    /// killed meanwhile, and with SIGKILL: being stopped, it would not act
    /// on SIGTERM.
    func finish(status: Int32) -> Never {
        for pid in children.all { kill(pid, SIGTERM) }
        var deadline = 100
        while !children.all.isEmpty && deadline > 0 {
            for pid in children.all {
                var ignored: Int32 = 0
                if waitpid(pid, &ignored, WNOHANG) == pid { forget(pid) }
            }
            if !children.all.isEmpty { usleep(20_000) }
            deadline -= 1
        }
        for pid in children.all {
            kill(pid, SIGKILL)
            var ignored: Int32 = 0
            waitpid(pid, &ignored, 0)
            forget(pid)
        }
        if let sentinel = children.sentinel {
            kill(sentinel, SIGKILL)
            var ignored: Int32 = 0
            waitpid(sentinel, &ignored, 0)
            children.sentinel = nil
        }
        unlink(options.agentSocketPath)
        exit(status)
    }

    func forget(_ pid: pid_t) {
        if children.ssh == pid { children.ssh = nil }
        if children.sshAdd == pid { children.sshAdd = nil }
        if children.agent == pid { children.agent = nil }
    }

    /// ssh's exit status, or 128 plus the signal that ended it, as a shell
    /// reports it.
    func exitStatus(_ status: Int32) -> Int32 {
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }

    /// This executable, which ssh runs as its askpass program.
    func executablePath() -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(getpid(), &buffer, UInt32(buffer.count))
        guard length > 0 else { return CommandLine.arguments[0] }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

// MARK: - Entry

private func currentEnvironment() -> [String: String] {
    var result: [String: String] = [:]
    var pointer = environ
    while let entry = pointer.pointee {
        let text = String(cString: entry)
        if let separator = text.firstIndex(of: "=") {
            result[String(text[..<separator])] = String(text[text.index(after: separator)...])
        }
        pointer += 1
    }
    return result
}

let environment = currentEnvironment()
if environment[AskpassEnvironment.role] == AskpassEnvironment.roleValue {
    runAskpass(environment: environment)
}
guard let options = SupervisorOptions(arguments: Array(CommandLine.arguments.dropFirst())) else {
    complain("usage: \(name) \(SupervisorOptions.command) --ssh <path> ... (started by BerryDB only)")
    exit(SupervisorExit.usage)
}
Supervisor(options: options, environment: environment).run()
