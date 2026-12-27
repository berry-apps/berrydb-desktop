import BerrySSHSupervisorCore
import Darwin

// The helper BerryTunnel starts for a tunnel on the system SSH engine. Three
// roles share the executable:
//
// - `supervise`: started by the app. It binds the agent sockets the app
//   passes it, runs ssh, and ends ssh when the app goes away. ssh signs in
//   through the agent the app serves on those sockets, so no key ever
//   reaches this process. ssh's standard error is this process's, which
//   the app reads. Through jump hosts, ssh starts one more ssh for each of
//   them (`ProxyJump`) by the bare name `ssh`, which the clean PATH
//   (`SupervisorEnvironment`) resolves to /usr/bin/ssh. Each inherits
//   ssh's environment, working folder, standard error and process group.
// - the askpass program: started by ssh, with the prompt as its only
//   argument and `BERRYDB_SSH_ROLE=askpass` in the environment the
//   supervisor gave ssh.
// - `check`: started by the release workflow's sandboxed launcher, it runs
//   `ssh -G` on the configuration in its working folder
//   (`SupervisorCheck`).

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

/// Sends `question` to the app over standard input, behind its length and a
/// random number, and waits for the answer with that number
/// (`Askpass.answerLength`). An answer with another one is to a question that
/// was given up before, and is passed over. ssh waits meanwhile, with
/// everything it forwards, so an app that does not answer has refused.
private func appAgrees(to question: String) -> Bool {
    var limit = timeval(tv_sec: 5, tv_usec: 0)
    guard setsockopt(0, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
        return false
    }
    let number = withUnsafeBytes(of: UInt64.random(in: .min ... .max)) { Array($0) }
    let body = number + Array(question.utf8)
    let length = withUnsafeBytes(of: UInt32(body.count).bigEndian) { Array($0) }
    guard (length + body).withUnsafeBytes({ writeAll(0, $0) }) else { return false }
    var answer = [UInt8](repeating: 0, count: Askpass.answerLength)
    while true {
        let count = recv(0, &answer, answer.count, MSG_WAITALL)
        if count < 0, errno == EINTR { continue }
        guard count == answer.count else { return false }
        if answer.starts(with: number) { return answer.last == 1 }
    }
}

private func runAskpass(environment: [String: String]) -> Never {
    let prompt = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ""
    let hosts = environment[AskpassEnvironment.hosts].flatMap(AskpassHost.decode) ?? []
    let (reply, presented) = Askpass.reply(
        to: prompt, hosts: hosts, asksAppAboutForwards: environment[AskpassEnvironment.forwards] == "1")
    if let presented, let folder = environment[AskpassEnvironment.report] {
        let report = folder + "/" + Askpass.reportFileName(alias: presented.alias)
        let descriptor = open(report, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if descriptor >= 0 {
            writeString(descriptor, presented.key.report)
            close(descriptor)
        }
    }
    switch reply {
    case .answer(let text):
        writeString(1, text + "\n")
        exit(0)
    case .askApp:
        guard appAgrees(to: prompt) else { exit(1) }
        writeString(1, "yes\n")
        exit(0)
    case .refuse:
        exit(1)
    }
}

/// A child's exit status, or 128 plus the signal that ended it, as a
/// shell reports it.
private func shellStatus(_ status: Int32) -> Int32 {
    let signal = status & 0x7f
    return signal == 0 ? (status >> 8) & 0xff : 128 + signal
}

// MARK: - Check

private func runCheck(_ check: SupervisorCheck, environment: [String: String]) -> Never {
    let pid: pid_t
    do {
        pid = try Spawn.start(
            SupervisorCheck.sshPath, arguments: check.sshArguments,
            environment: SupervisorEnvironment.clean(from: environment), stdin: .devNull, stdout: .inherit,
            stderr: .inherit, newSession: false)
    } catch {
        complain("\(error)")
        exit(SupervisorExit.setupFailed)
    }
    var status: Int32 = 0
    while waitpid(pid, &status, 0) < 0 {
        guard errno == EINTR else {
            complain("cannot wait for ssh: \(String(cString: strerror(errno)))")
            exit(SupervisorExit.setupFailed)
        }
    }
    exit(shellStatus(status))
}

// MARK: - Supervisor

/// The processes the supervisor started and has not reaped.
private struct Children {
    var sentinel: pid_t?
    var ssh: pid_t?

    /// Every child but the sentinel, which `finish` ends last.
    var all: [pid_t] { [ssh].compactMap { $0 } }
}

private enum Event {
    case parentGone
    case exited(pid_t, status: Int32)
    case timeout
}

private final class Supervisor {
    let options: SupervisorOptions
    let parent: pid_t
    let queue: Int32
    var children = Children()
    var environment: [String: String]
    /// The agent sockets this process bound, removed again by `finish`.
    var boundSockets: [String] = []

    init(options: SupervisorOptions, environment: [String: String]) {
        self.options = options
        self.parent = getppid()
        self.queue = kqueue()
        self.environment = SupervisorEnvironment.clean(from: environment)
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
        var standardInput = kevent(
            ident: 0, filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: nil)
        _ = kevent(queue, &standardInput, 1, nil, 0, nil)

        bindAgentSockets()
        startSentinel()
        startSSH()

        while true {
            switch nextEvent(timeout: nil) {
            case .parentGone:
                finish(status: 0)
            case .exited(let pid, let status):
                if pid == children.sentinel { sentinelEnded() }
                if pid == children.ssh {
                    children.ssh = nil
                    finish(status: shellStatus(status))
                }
            case .timeout:
                continue
            }
        }
    }

    /// Binds descriptors 3 and on, the unbound sockets the app created and
    /// passed, at their names in this process's working folder, the
    /// connection folder, and listens on each. The names are relative, so
    /// they fit in `sun_path` however deep the folder is, which the app,
    /// whose threads share one working folder it cannot change, could not
    /// bind itself. Each socket is shared with the app, which accepts on
    /// it; this process closes its copy, so only the app serves it. The
    /// file is created with mode 0600 (umask 0177 around `bind`), so only
    /// this user can connect, and the app checks each peer besides.
    func bindAgentSockets() {
        let previous = umask(0o177)
        defer { umask(previous) }
        for index in 0..<options.agentSockets {
            let descriptor = Int32(3 + index)
            let name = SupervisorOptions.agentSocketName(index)
            var status = stat()
            var type: Int32 = 0
            var typeLength = socklen_t(MemoryLayout<Int32>.size)
            guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFSOCK,
                  getsockopt(descriptor, SOL_SOCKET, SO_TYPE, &type, &typeLength) == 0, type == SOCK_STREAM
            else {
                complain("descriptor \(descriptor) is not the agent socket")
                finish(status: SupervisorExit.setupFailed)
            }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(name.utf8)) }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0 else {
                complain("could not bind the agent socket: \(String(cString: strerror(errno)))")
                finish(status: SupervisorExit.setupFailed)
            }
            boundSockets.append(name)
            guard listen(descriptor, 4) == 0 else {
                complain("could not listen on the agent socket: \(String(cString: strerror(errno)))")
                finish(status: SupervisorExit.setupFailed)
            }
            close(descriptor)
        }
    }

    func start(_ path: String, _ arguments: [String], environment: [String: String], stdin: Spawn.Stream) -> pid_t {
        do {
            let pid = try Spawn.start(
                path, arguments: arguments, environment: environment, stdin: stdin, stdout: .devNull,
                stderr: .inherit, newSession: false, processGroup: children.sentinel ?? 0)
            _ = watchExit(of: pid)
            return pid
        } catch {
            complain("\(error)")
            finish(status: SupervisorExit.setupFailed)
        }
    }

    /// A stopped process that leads the process group ssh runs in, with
    /// the ssh it starts for each jump host.
    ///
    /// Nothing else ends them when this supervisor is killed with SIGKILL,
    /// alone or together with the app, and in the App Sandbox a later
    /// launch of the app cannot: kill(2) on a process an earlier run
    /// started returns EPERM. The kernel can. When a process exit orphans
    /// a process group that has a stopped member, every member gets SIGHUP
    /// and then SIGCONT (POSIX `_exit()`, "Consequences of Process
    /// Termination"; `orphanpg()` in XNU). The group is orphaned when this
    /// supervisor, the parent of its members, goes, as launchd, which
    /// inherits them, is in another session. ssh ends on SIGHUP. Observed
    /// on macOS 27.3 with a sandboxed, ad-hoc signed probe: the group's
    /// processes ended when their parent was killed, and kept running
    /// without the stopped member. A controlling terminal, whose loss would
    /// also send SIGHUP, is not available there: TIOCSCTTY returns EPERM in
    /// the sandbox.
    ///
    /// Its report also tells the app that the agent sockets listen, and
    /// which process group to admit agent connections from.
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

    /// Without the stopped member nothing would end ssh should this
    /// supervisor be killed, so the tunnel ends instead.
    func sentinelEnded() -> Never {
        children.sentinel = nil
        complain("the process group's stopped member ended")
        finish(status: SupervisorExit.setupFailed)
    }

    func startSSH() {
        var environment = environment
        if options.askpass != nil || options.asksAppAboutForwards {
            environment["SSH_ASKPASS"] = executablePath()
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            environment[AskpassEnvironment.role] = AskpassEnvironment.roleValue
        }
        if options.asksAppAboutForwards { environment[AskpassEnvironment.forwards] = "1" }
        if let askpass = options.askpass {
            environment[AskpassEnvironment.hosts] = AskpassHost.encode(askpass.hosts)
            environment[AskpassEnvironment.report] = askpass.reportDirectory
        }
        let app = Int32(3 + options.agentSockets)
        let pid = start(
            options.sshPath, ["ssh", "-N", "-F", options.configPath, options.alias], environment: environment,
            stdin: options.asksAppAboutForwards ? .descriptor(app) : .devNull)
        if options.asksAppAboutForwards { close(app) }
        children.ssh = pid
        report(.init(role: .ssh, pid: pid))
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
            // The app writes nothing; its input ending means it has gone.
            if event.flags & UInt16(EV_EOF) != 0 && event.data == 0 { return .parentGone }
            var received = [UInt8](repeating: 0, count: 256)
            _ = read(0, &received, received.count)
            return .timeout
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

    /// Ends ssh, then exits with `status`. An ssh that has not ended two
    /// seconds after SIGTERM is killed. The sentinel goes last, so the
    /// others can still be hung up should this process be killed
    /// meanwhile, and with SIGKILL: being stopped, it would not act on
    /// SIGTERM. The agent sockets' files go too; the app has stopped
    /// serving them by then or is about to.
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
        for name in boundSockets { unlink(name) }
        exit(status)
    }

    func forget(_ pid: pid_t) {
        if children.ssh == pid { children.ssh = nil }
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
if let check = SupervisorCheck(arguments: Array(CommandLine.arguments.dropFirst())) {
    runCheck(check, environment: environment)
}
guard let options = SupervisorOptions(arguments: Array(CommandLine.arguments.dropFirst())) else {
    complain("usage: \(name) \(SupervisorOptions.command) --ssh <path> ... (started by BerryDB only)")
    exit(SupervisorExit.usage)
}
Supervisor(options: options, environment: environment).run()
