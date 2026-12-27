import BerrySSHSupervisorCore
import Foundation
import Testing

/// The built supervisor, run with a shell script in place of ssh and given
/// unbound agent sockets as the app gives them. The script records its
/// arguments and environment and then waits, or fails the way ssh does.
@Suite("SSH supervisor lifecycle", .serialized)
struct SupervisorLifecycleTests {
    /// The supervisor built with the test bundle, in the same products
    /// directory, the way the berrydb-mcp tests find their helper.
    static let binary = Bundle(for: Collected.self).bundleURL.deletingLastPathComponent()
        .appendingPathComponent("berrydb-ssh-supervisor")

    /// A folder with a short path, the supervisor's working folder, where
    /// it binds the agent sockets.
    final class Sandbox {
        let directory: URL
        var config: String { directory.appendingPathComponent("config").path }
        var recorded: URL { directory.appendingPathComponent("ssh.log") }
        var reportDirectory: String { directory.path }
        var report: String { directory.appendingPathComponent(Askpass.reportFileName(alias: "hop0")).path }
        func socket(_ index: Int) -> String { directory.appendingPathComponent("a\(index)").path }

        init() throws {
            directory = URL(fileURLWithPath: "/tmp/bss-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        /// A stand-in for ssh. `body` runs after the script has written its
        /// arguments and environment to `recorded`.
        func fakeSSH(_ body: String) throws -> String {
            let path = directory.appendingPathComponent("ssh").path
            let script = """
                #!/bin/sh
                printf '%s\\n' "$*" > '\(recorded.path).tmp'
                env | sort >> '\(recorded.path).tmp'
                mv '\(recorded.path).tmp' '\(recorded.path)'
                \(body)
                """
            try script.write(toFile: path, atomically: true, encoding: .utf8)
            chmod(path, 0o755)
            return path
        }

        func options(
            ssh: String, agentSockets: Int = 1, askpass: SupervisorOptions.AskpassOptions? = nil,
            asksAppAboutForwards: Bool = false
        ) -> SupervisorOptions {
            SupervisorOptions(
                sshPath: ssh, configPath: config, alias: "hop0", agentSockets: agentSockets, askpass: askpass,
                asksAppAboutForwards: asksAppAboutForwards)
        }

        func waitForRecordedSSH() throws -> [String] {
            try waitUntil { FileManager.default.fileExists(atPath: recorded.path) }
            return try String(contentsOf: recorded, encoding: .utf8).split(separator: "\n").map(String.init)
        }
    }

    /// A running process started as the app starts the supervisor: in the
    /// sandbox folder, its standard input a pipe this test holds, and the
    /// agent sockets, unbound, as descriptors 3 and on. The test keeps its
    /// own copy of each socket, as the app does to accept on it.
    final class Running {
        let pid: pid_t
        let input: Int32
        let sockets: [Int32]
        private let outputText = Collected()
        private let errorText = Collected()
        private var status: Int32?

        init(
            _ executable: String, arguments: [String], environment: [String: String], directory: String,
            sockets count: Int, passing: [Int32]? = nil
        ) throws {
            sockets = try (0..<count).map { _ in
                let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
                try #require(descriptor >= 0)
                _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
                return descriptor
            }
            let stdin = try Spawn.pipe()
            let stdout = try Spawn.pipe()
            let stderr = try Spawn.pipe()
            pid = try Spawn.start(
                executable, arguments: [executable] + arguments, environment: environment,
                stdin: .descriptor(stdin.read), stdout: .descriptor(stdout.write), stderr: .descriptor(stderr.write),
                newSession: false, directory: directory, descriptors: passing ?? sockets)
            close(stdin.read)
            close(stdout.write)
            close(stderr.write)
            input = stdin.write
            Self.read(stdout.read, into: outputText)
            Self.read(stderr.read, into: errorText)
        }

        deinit {
            closeInput()
            for socket in sockets { close(socket) }
            if status == nil {
                kill(pid, SIGKILL)
                var ignored: Int32 = 0
                waitpid(pid, &ignored, 0)
            }
        }

        private static func read(_ descriptor: Int32, into text: Collected) {
            let thread = Thread {
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = Darwin.read(descriptor, &buffer, buffer.count)
                    if count > 0 {
                        text.append(Data(buffer[0..<count]))
                    } else if count < 0 && errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
                close(descriptor)
                text.end()
            }
            thread.start()
        }

        private var inputClosed = false

        /// The app closing its end of the pipe, as it does on close and as
        /// the kernel does when the app exits.
        func closeInput() {
            guard !inputClosed else { return }
            inputClosed = true
            close(input)
        }

        var stdout: String { outputText.text }
        var stderr: String { errorText.text }

        func reported() throws -> (sentinel: pid_t, ssh: pid_t) {
            try waitUntil { stdout.contains("ssh ") }
            let reports = stdout.split(separator: "\n").compactMap(ChildReport.init(line:))
            let sentinel = try #require(reports.first { $0.role == .sentinel })
            let ssh = try #require(reports.first { $0.role == .ssh })
            return (sentinel.pid, ssh.pid)
        }

        var isRunning: Bool {
            guard status == nil else { return false }
            var raw: Int32 = 0
            if waitpid(pid, &raw, WNOHANG) == pid {
                status = raw
                return false
            }
            return true
        }

        /// Waits until both pipes have reached their end. The exit can be
        /// seen before the reader threads have read the last bytes, and a
        /// release dry run once found stderr still empty right after the
        /// supervisor had exited with its message written.
        func waitForOutputToEnd() throws {
            try waitUntil { outputText.isComplete && errorText.isComplete }
        }

        /// The exit status, or 128 plus the signal, as `Process` reports it.
        func waitForExit() throws -> Int32 {
            try waitUntil { !isRunning }
            let raw = status ?? 0
            return raw & 0x7f == 0 ? (raw >> 8) & 0xff : raw & 0x7f
        }
    }

    static let appEnvironment = [
        "PATH": "/usr/bin:/bin", "HOME": NSTemporaryDirectory(), "TMPDIR": NSTemporaryDirectory(),
        "BERRYDB_TEST_APP_ONLY": "1",
    ]

    private func start(
        _ sandbox: Sandbox, ssh: String, agentSockets: Int = 1, askpass: SupervisorOptions.AskpassOptions? = nil,
        passing: [Int32]? = nil
    ) throws -> Running {
        try Running(
            Self.binary.path, arguments: sandbox.options(ssh: ssh, agentSockets: agentSockets, askpass: askpass).arguments,
            environment: Self.appEnvironment, directory: sandbox.directory.path, sockets: agentSockets, passing: passing)
    }

    /// The supervisor started under a shell that stands in for the app, so
    /// the test can kill the parent. The shell passes the agent socket on as
    /// descriptor 3; a background command's input would be /dev/null without
    /// the explicit redirection.
    private func startUnderShell(_ sandbox: Sandbox, ssh: String) throws -> Running {
        let arguments = sandbox.options(ssh: ssh).arguments.map { "'\($0)'" }.joined(separator: " ")
        return try Running(
            "/bin/sh",
            arguments: ["-c", "exec 9<&0; '\(Self.binary.path)' \(arguments) <&9 & echo \"supervisor $!\"; wait"],
            environment: Self.appEnvironment, directory: sandbox.directory.path, sockets: 1)
    }

    /// Connects to `path` and accepts the connection on `listener`, the
    /// test's own copy of the socket the supervisor bound there.
    private func acceptsThroughOwnCopy(_ listener: Int32, path: String) -> Bool {
        let client = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(client) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(client, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return false }
        let accepted = accept(listener, nil, nil)
        guard accepted >= 0 else { return false }
        close(accepted)
        return true
    }

    /// The agent socket is bound, listening and owner-only by the time the
    /// supervisor reports its process group, before ssh starts; the app
    /// accepts on its own copy.
    @Test func theAgentSocketListensBeforeSSHStartsAndSSHGetsAConfigAndACleanEnvironment() throws {
        let sandbox = try Sandbox()
        let supervisor = try start(sandbox, ssh: try sandbox.fakeSSH("exec /bin/sleep 600"))
        try waitUntil { supervisor.stdout.contains("sentinel ") }
        var status = stat()
        #expect(lstat(sandbox.socket(0), &status) == 0 && status.st_mode & S_IFMT == S_IFSOCK)
        #expect(status.st_mode & 0o777 == 0o600)
        #expect(acceptsThroughOwnCopy(supervisor.sockets[0], path: sandbox.socket(0)))
        let (sentinel, ssh) = try supervisor.reported()

        let recorded = try sandbox.waitForRecordedSSH()
        #expect(recorded.first == "-N -F \(sandbox.config) hop0")
        #expect(recorded.contains("PATH=/usr/bin:/bin"))
        #expect(recorded.contains("SHELL=/bin/sh"))
        #expect(!recorded.contains { $0.hasPrefix("BERRYDB_TEST_APP_ONLY") })
        #expect(!recorded.contains { $0.hasPrefix("SSH_ASKPASS") })
        #expect(!recorded.contains { $0.hasPrefix("SSH_AUTH_SOCK") })
        #expect(getpgid(ssh) == sentinel)

        supervisor.closeInput()
        #expect(try supervisor.waitForExit() == 0)
        #expect(!isAlive(ssh) && !isAlive(sentinel))
        #expect(!FileManager.default.fileExists(atPath: sandbox.socket(0)))
    }

    /// Through jump hosts each server of the route has its own socket.
    @Test func everyAgentSocketOfTheRouteIsBound() throws {
        let sandbox = try Sandbox()
        let supervisor = try start(sandbox, ssh: try sandbox.fakeSSH("exec /bin/sleep 600"), agentSockets: 3)
        _ = try supervisor.reported()
        for index in 0..<3 {
            #expect(acceptsThroughOwnCopy(supervisor.sockets[index], path: sandbox.socket(index)))
        }
        supervisor.closeInput()
        #expect(try supervisor.waitForExit() == 0)
        #expect((0..<3).allSatisfy { !FileManager.default.fileExists(atPath: sandbox.socket($0)) })
    }

    @Test func aMissingAgentSocketStartsNothing() throws {
        let sandbox = try Sandbox()
        let first = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(first) }
        let supervisor = try start(
            sandbox, ssh: try sandbox.fakeSSH("exec /bin/sleep 600"), agentSockets: 2, passing: [first])
        #expect(try supervisor.waitForExit() == SupervisorExit.setupFailed)
        #expect(supervisor.stdout.isEmpty)
        try supervisor.waitForOutputToEnd()
        #expect(supervisor.stderr.contains("descriptor 4 is not the agent socket"))
        #expect(!FileManager.default.fileExists(atPath: sandbox.recorded.path))
        #expect(!FileManager.default.fileExists(atPath: sandbox.socket(0)))
    }

    @Test func aDescriptorThatIsNotASocketStartsNothing() throws {
        let sandbox = try Sandbox()
        let ends = try Spawn.pipe()
        defer { close(ends.read); close(ends.write) }
        let supervisor = try start(sandbox, ssh: try sandbox.fakeSSH("exec /bin/sleep 600"), passing: [ends.read])
        #expect(try supervisor.waitForExit() == SupervisorExit.setupFailed)
        #expect(supervisor.stdout.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: sandbox.recorded.path))
    }

    /// A file already at the socket's name is not replaced.
    @Test func aSocketNameAlreadyTakenStartsNothing() throws {
        let sandbox = try Sandbox()
        try Data().write(to: URL(fileURLWithPath: sandbox.socket(0)))
        let supervisor = try start(sandbox, ssh: try sandbox.fakeSSH("exec /bin/sleep 600"))
        #expect(try supervisor.waitForExit() == SupervisorExit.setupFailed)
        try supervisor.waitForOutputToEnd()
        #expect(supervisor.stderr.contains("could not bind the agent socket"))
        #expect(!FileManager.default.fileExists(atPath: sandbox.recorded.path))
        #expect(FileManager.default.fileExists(atPath: sandbox.socket(0)))
    }

    @Test func askingSSHGetsThisExecutableAsItsAskpassProgram() throws {
        let sandbox = try Sandbox()
        let supervisor = try start(
            sandbox, ssh: try sandbox.fakeSSH("exec /bin/sleep 600"),
            askpass: .init(
                hosts: [AskpassHost(alias: "hop0", pin: AskpassTests.pinned), AskpassHost(alias: "hop1")],
                reportDirectory: sandbox.reportDirectory))
        _ = try supervisor.reported()

        let recorded = try sandbox.waitForRecordedSSH()
        #expect(recorded.contains("SSH_ASKPASS=\(Self.binary.resolvingSymlinksInPath().path)"))
        #expect(recorded.contains("SSH_ASKPASS_REQUIRE=force"))
        #expect(recorded.contains("\(AskpassEnvironment.role)=\(AskpassEnvironment.roleValue)"))
        #expect(recorded.contains("\(AskpassEnvironment.hosts)=hop0=\(AskpassTests.pinned),hop1"))
        #expect(recorded.contains("\(AskpassEnvironment.report)=\(sandbox.reportDirectory)"))
        supervisor.closeInput()
        _ = try supervisor.waitForExit()
    }

    /// The descriptor after the agent sockets is ssh's standard input, where
    /// its askpass program finds the app.
    @Test func sshIsStartedWithTheWayToTheApp() throws {
        let sandbox = try Sandbox()
        let (app, shared) = try socketPair()
        defer { close(app) }
        let agent = socket(AF_UNIX, SOCK_STREAM, 0)
        let ssh = try sandbox.fakeSSH("echo question >&0; exec /bin/sleep 600")
        let options = sandbox.options(ssh: ssh, asksAppAboutForwards: true)
        let supervisor = try Running(
            Self.binary.path, arguments: options.arguments, environment: Self.appEnvironment,
            directory: sandbox.directory.path, sockets: 0, passing: [agent, shared])
        close(agent)
        close(shared)
        let recorded = try sandbox.waitForRecordedSSH()
        #expect(recorded.contains("SSH_ASKPASS_REQUIRE=force"))
        #expect(recorded.contains("\(AskpassEnvironment.role)=\(AskpassEnvironment.roleValue)"))
        #expect(recorded.contains("\(AskpassEnvironment.forwards)=1"))
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = read(app, &buffer, buffer.count)
        #expect(String(decoding: buffer.prefix(max(0, count)), as: UTF8.self) == "question\n")
        supervisor.closeInput()
        _ = try supervisor.waitForExit()
    }

    /// The app killed outright: the supervisor's parent ends while its
    /// standard input is still open, here held by the test, so only the
    /// watch on the parent's exit can notice.
    @Test func theParentDyingEndsSSH() throws {
        let sandbox = try Sandbox()
        let parent = try startUnderShell(sandbox, ssh: try sandbox.fakeSSH("exec /bin/sleep 600"))
        let (sentinel, ssh) = try parent.reported()
        #expect(isAlive(sentinel) && isAlive(ssh))

        kill(parent.pid, SIGKILL)
        try waitUntil { !isAlive(sentinel) && !isAlive(ssh) }
        try waitUntil { !FileManager.default.fileExists(atPath: sandbox.socket(0)) }
    }

    /// The supervisor killed with SIGKILL cannot end its children, and in
    /// the sandbox a later launch of the app cannot signal them either.
    /// They are in a process group with a stopped member, so the kernel
    /// hangs them up when the supervisor's exit orphans the group.
    @Test func theSupervisorKilledOutrightLeavesNothingRunning() throws {
        let sandbox = try Sandbox()
        let supervisor = try start(sandbox, ssh: try sandbox.fakeSSH("exec /bin/sleep 600"))
        let (sentinel, ssh) = try supervisor.reported()
        #expect(isStopped(sentinel))
        #expect(getpgid(ssh) == sentinel)

        kill(supervisor.pid, SIGKILL)
        try waitUntil { !isAlive(ssh) && !isAlive(sentinel) }
    }

    /// The app and the supervisor killed together, as by `killall -9` or
    /// the system reclaiming memory: nothing is left to notice the parent's
    /// exit.
    @Test func theSupervisorAndItsParentKilledTogetherLeaveNothingRunning() throws {
        let sandbox = try Sandbox()
        let parent = try startUnderShell(sandbox, ssh: try sandbox.fakeSSH("exec /bin/sleep 600"))
        let (sentinel, ssh) = try parent.reported()
        let line = try #require(parent.stdout.split(separator: "\n").first { $0.hasPrefix("supervisor ") })
        let supervisorPID = try #require(pid_t(line.dropFirst("supervisor ".count)))

        kill(supervisorPID, SIGKILL)
        kill(parent.pid, SIGKILL)
        try waitUntil { !isAlive(ssh) && !isAlive(sentinel) }
    }

    @Test func aNormalEndAlsoEndsTheStoppedGroupMember() throws {
        let sandbox = try Sandbox()
        let supervisor = try start(sandbox, ssh: try sandbox.fakeSSH("exec /bin/sleep 600"))
        let (sentinel, _) = try supervisor.reported()
        supervisor.closeInput()
        #expect(try supervisor.waitForExit() == 0)
        #expect(!isAlive(sentinel))
    }

    @Test func sshFailingPassesOnItsStatusAndErrors() throws {
        let sandbox = try Sandbox()
        let supervisor = try start(
            sandbox, ssh: try sandbox.fakeSSH("echo 'Permission denied (publickey).' >&2; exit 255"))
        _ = try supervisor.reported()

        #expect(try supervisor.waitForExit() == 255)
        try supervisor.waitForOutputToEnd()
        #expect(supervisor.stderr.contains("Permission denied (publickey)."))
        #expect(!FileManager.default.fileExists(atPath: sandbox.socket(0)))
    }

    @Test func sshEndingOnASignalIsReportedAsAShellWould() throws {
        let sandbox = try Sandbox()
        let supervisor = try start(sandbox, ssh: try sandbox.fakeSSH("kill -KILL $$"))
        #expect(try supervisor.waitForExit() == 128 + SIGKILL)
    }

    @Test func aTerminationSignalEndsEverything() throws {
        let sandbox = try Sandbox()
        let supervisor = try start(sandbox, ssh: try sandbox.fakeSSH("exec /bin/sleep 600"))
        let (sentinel, ssh) = try supervisor.reported()

        kill(supervisor.pid, SIGTERM)
        #expect(try supervisor.waitForExit() == 0)
        #expect(!isAlive(sentinel) && !isAlive(ssh))
    }

    // MARK: Askpass role

    private func askpass(_ prompt: String, pin: String?, report: String) throws -> (status: Int32, output: String) {
        let environment = [
            AskpassEnvironment.role: AskpassEnvironment.roleValue,
            AskpassEnvironment.hosts: AskpassHost.encode([AskpassHost(alias: "hop0", pin: pin)]),
            AskpassEnvironment.report: report,
        ]
        let process = Process()
        process.executableURL = Self.binary
        process.arguments = [prompt]
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, text)
    }

    /// Two connected sockets that no child inherits, whose reads end after
    /// ten seconds.
    private func socketPair() throws -> (Int32, Int32) {
        var ends: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        var limit = timeval(tv_sec: 10, tv_usec: 0)
        for end in ends {
            _ = fcntl(end, F_SETFD, FD_CLOEXEC)
            setsockopt(end, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        }
        return (ends[0], ends[1])
    }

    /// ssh takes an empty answer with status 0 for a yes, so every answer but
    /// the app's yes ends the program with a failure. An answer that came too
    /// late for the question before counts for neither side.
    @Test(arguments: ["yes", "no", "gone", "late no, yes", "late yes, no"])
    func asAskpassItSaysYesToAForwardOnlyForTheApp(answer: String) throws {
        let question = "Open local forward ./f1:-2 -> 10.0.0.1:5432 on bastion?"
        let (app, shared) = try socketPair()
        let output = try Spawn.pipe()
        let environment = [
            AskpassEnvironment.role: AskpassEnvironment.roleValue, AskpassEnvironment.forwards: "1",
        ]
        let pid = try Spawn.start(
            Self.binary.path, arguments: ["askpass", question], environment: environment,
            stdin: .descriptor(shared), stdout: .descriptor(output.write), stderr: .devNull, newSession: false)
        close(shared)
        close(output.write)
        var asked = [UInt8](repeating: 0, count: 12 + question.utf8.count)
        #expect(recv(app, &asked, asked.count, MSG_WAITALL) == asked.count)
        #expect(asked.prefix(4) == [0, 0, 0, UInt8(8 + question.utf8.count)])
        #expect(asked.dropFirst(12).elementsEqual(question.utf8))
        let number = Array(asked[4..<12])
        let isYes = answer.hasSuffix("yes")
        var reply: [UInt8] = []
        if answer.hasPrefix("late") {
            reply += number.map { ~$0 }
            reply.append(isYes ? 0 : 1)
        }
        if answer != "gone" { reply += number + [isYes ? 1 : 0] }
        #expect(write(app, reply, reply.count) == reply.count)
        close(app)
        let printed = FileHandle(fileDescriptor: output.read, closeOnDealloc: true).readDataToEndOfFile()
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        #expect(String(decoding: printed, as: UTF8.self) == (isYes ? "yes\n" : ""))
        #expect((status == 0) == isYes)
    }

    static let presented = "SHA256:jwcUTA9m97/PENHTx2+U3sLGO5dA1wQ6JsadKMFsYz4"
    static let question = """
        The authenticity of host 'hop0 ([127.0.0.1]:22999)' can't be established.
        RSA key fingerprint is: \(presented)
        This key is not known by any other names.
        """ + "\nAre you sure you want to continue connecting (yes/no/[fingerprint])? "

    @Test func asAskpassItAnswersWithThePinAndRecordsWhatSSHShowed() throws {
        let sandbox = try Sandbox()
        let result = try askpass(Self.question, pin: AskpassTests.pinned, report: sandbox.reportDirectory)
        #expect(result.status == 0)
        #expect(result.output == AskpassTests.pinned + "\n")
        #expect(try String(contentsOfFile: sandbox.report, encoding: .utf8) == Self.presented + " RSA\n")
    }

    @Test func asAskpassItRefusesASecretPrompt() throws {
        let sandbox = try Sandbox()
        let result = try askpass("Enter passphrase for key '/tmp/id': ", pin: nil, report: sandbox.reportDirectory)
        #expect(result.status == 1)
        #expect(result.output.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: sandbox.report))
    }
}

@Suite("SSH supervisor options")
struct SupervisorOptionsTests {
    @Test(arguments: [
        nil, SupervisorOptions.AskpassOptions(hosts: [AskpassHost(alias: "hop0")], reportDirectory: "/r"),
        SupervisorOptions.AskpassOptions(
            hosts: [AskpassHost(alias: "hop0", pin: AskpassTests.pinned), AskpassHost(alias: "hop1")],
            reportDirectory: "/r"),
    ])
    func argumentsRoundTrip(askpass: SupervisorOptions.AskpassOptions?) {
        let options = SupervisorOptions(configPath: "/c", alias: "hop1", agentSockets: 2, askpass: askpass)
        #expect(SupervisorOptions(arguments: options.arguments) == options)
    }

    @Test func theQuestionAboutForwardsRoundTrips() {
        let options = SupervisorOptions(configPath: "/c", alias: "hop0", askpass: nil, asksAppAboutForwards: true)
        #expect(SupervisorOptions(arguments: options.arguments) == options)
        let other = options.arguments.map { $0 == "ask" ? "yes" : $0 }
        #expect(SupervisorOptions(arguments: other) == nil)
    }

    @Test func anythingElseIsRefused() {
        let valid = SupervisorOptions(configPath: "/c", alias: "hop0", askpass: nil).arguments
        #expect(SupervisorOptions(arguments: []) == nil)
        #expect(SupervisorOptions(arguments: ["run"] + valid.dropFirst()) == nil)
        #expect(SupervisorOptions(arguments: valid + ["--extra", "1"]) == nil)
        #expect(SupervisorOptions(arguments: valid + ["--askpass-hosts", "hop0"]) == nil)
        #expect(SupervisorOptions(arguments: valid + ["--askpass-report", "/r", "--askpass-hosts", "../x"]) == nil)
        #expect(SupervisorOptions(arguments: valid.map { $0 == "1" ? "0" : $0 }) == nil)
        #expect(SupervisorOptions(arguments: valid.map { $0 == "1" ? "16" : $0 })?.agentSockets == 16)
        #expect(SupervisorOptions(arguments: valid.map { $0 == "1" ? "17" : $0 }) == nil)
        #expect(SupervisorOptions(arguments: Array(valid.dropLast())) == nil)
        // The options of the supervisor that ran ssh-agent are not read.
        #expect(SupervisorOptions(arguments: valid + ["--ssh-agent", "/usr/bin/ssh-agent"]) == nil)
    }

    @Test func aReportLineNamesTheRoleAndPID() {
        #expect(ChildReport(line: "sentinel 123") == ChildReport(role: .sentinel, pid: 123))
        #expect(ChildReport(line: "agent 123") == nil)
        #expect(ChildReport(line: ChildReport(role: .ssh, pid: 9).line.dropLast()) == ChildReport(role: .ssh, pid: 9))
        #expect(ChildReport(line: "ssh 1") == nil)
        #expect(ChildReport(line: "shell 12") == nil)
        #expect(ChildReport(line: "ssh 12 13") == nil)
    }
}

/// Text read from a pipe on another thread.
final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    private var ended = false

    func append(_ data: Data) { lock.withLock { bytes += data } }
    func end() { lock.withLock { ended = true } }
    var text: String { lock.withLock { String(decoding: bytes, as: UTF8.self) } }
    /// True once the pipe reached its end, so `text` holds everything the
    /// process and its children wrote.
    var isComplete: Bool { lock.withLock { ended } }
}

struct Timeout: Error {}

/// Polls `condition` every 20 ms.
func waitUntil(seconds: Double = 150, _ condition: () throws -> Bool) throws {
    let deadline = Date().addingTimeInterval(seconds)
    while try !condition() {
        guard Date() < deadline else { throw Timeout() }
        usleep(20_000)
    }
}

func isAlive(_ pid: pid_t) -> Bool {
    kill(pid, 0) == 0 || errno == EPERM
}

func isStopped(_ pid: pid_t) -> Bool {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size && info.pbi_status == SSTOP
}

@discardableResult
func run(_ path: String, _ arguments: [String], environment: [String: String] = ["PATH": "/usr/bin:/bin"]) throws
    -> String
{
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.environment = environment
    let output = Pipe()
    process.standardOutput = output
    try process.run()
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    return text
}
