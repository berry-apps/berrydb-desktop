import BerrySSHSupervisorCore
import Foundation
import Testing

/// The built supervisor, run with the real ssh-agent and ssh-add of
/// /usr/bin and a shell script in place of ssh. The script records its
/// arguments and environment and then waits, or fails the way ssh does.
@Suite("SSH supervisor lifecycle", .serialized)
struct SupervisorLifecycleTests {
    /// The supervisor built with the test bundle, in the same products
    /// directory, the way the berrydb-mcp tests find their helper.
    static let binary = Bundle(for: Collected.self).bundleURL.deletingLastPathComponent()
        .appendingPathComponent("berrydb-ssh-supervisor")

    /// A folder with a short path, since the agent socket in it must fit in
    /// the 104 bytes of `sun_path`, and a fresh ed25519 key.
    final class Sandbox {
        let directory: URL
        var socket: String { directory.appendingPathComponent("a").path }
        var config: String { directory.appendingPathComponent("config").path }
        var recorded: URL { directory.appendingPathComponent("ssh.log") }
        var reportDirectory: String { directory.path }
        var report: String { directory.appendingPathComponent(Askpass.reportFileName(alias: "hop0")).path }
        let privateKey: Data
        let publicKey: String

        init() throws {
            directory = URL(fileURLWithPath: "/tmp/bss-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let keyPath = directory.appendingPathComponent("id").path
            try run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", "lifecycle", "-f", keyPath])
            privateKey = try Data(contentsOf: URL(fileURLWithPath: keyPath))
            try FileManager.default.removeItem(atPath: keyPath)
            publicKey = try String(contentsOfFile: keyPath + ".pub", encoding: .utf8)
                .split(separator: " ").prefix(2).joined(separator: " ")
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
            ssh: String, keyCount: Int = 1, askpass: SupervisorOptions.AskpassOptions? = nil
        ) -> SupervisorOptions {
            SupervisorOptions(
                sshPath: ssh, configPath: config, alias: "hop0", keyCount: keyCount, agentSocketPath: socket,
                keyLifetimeSeconds: 30, askpass: askpass)
        }

        /// Another fresh ed25519 key, private and public halves.
        func anotherKey(_ name: String) throws -> (privateKey: Data, publicKey: String) {
            let keyPath = directory.appendingPathComponent(name).path
            try run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", name, "-f", keyPath])
            defer { try? FileManager.default.removeItem(atPath: keyPath) }
            let publicKey = try String(contentsOfFile: keyPath + ".pub", encoding: .utf8)
                .split(separator: " ").prefix(2).joined(separator: " ")
            return (try Data(contentsOf: URL(fileURLWithPath: keyPath)), publicKey)
        }

        func waitForRecordedSSH() throws -> [String] {
            try waitUntil { FileManager.default.fileExists(atPath: recorded.path) }
            return try String(contentsOf: recorded, encoding: .utf8).split(separator: "\n").map(String.init)
        }
    }

    /// A running supervisor whose standard input is a pipe this test holds.
    final class Running {
        let process = Process()
        let input = Pipe()
        private let output = Pipe()
        private let errors = Pipe()
        private let outputText = Collected()
        private let errorText = Collected()

        init(_ executable: URL, arguments: [String], environment: [String: String]) throws {
            process.executableURL = executable
            process.arguments = arguments
            process.environment = environment
            process.standardInput = input
            process.standardOutput = output
            process.standardError = errors
            output.fileHandleForReading.readabilityHandler = { [outputText] in outputText.append($0.availableData) }
            errors.fileHandleForReading.readabilityHandler = { [errorText] in errorText.append($0.availableData) }
            try process.run()
        }

        var stdout: String { outputText.text }
        var stderr: String { errorText.text }

        func send(key: Data) {
            input.fileHandleForWriting.write(Data(KeyFrame.header(length: key.count)) + key)
        }

        func reported() throws -> (agent: pid_t, ssh: pid_t) {
            try waitUntil { stdout.contains("ssh ") }
            let reports = stdout.split(separator: "\n").compactMap(ChildReport.init(line:))
            let agent = try #require(reports.first { $0.role == .agent })
            let ssh = try #require(reports.first { $0.role == .ssh })
            return (agent.pid, ssh.pid)
        }

        func reportedSentinel() throws -> pid_t {
            try waitUntil { stdout.contains("sentinel ") }
            let reports = stdout.split(separator: "\n").compactMap(ChildReport.init(line:))
            return try #require(reports.first { $0.role == .sentinel }).pid
        }

        func waitForExit() throws -> Int32 {
            try waitUntil(seconds: 10) { !process.isRunning }
            return process.terminationStatus
        }
    }

    static let appEnvironment = [
        "PATH": "/usr/bin:/bin", "HOME": NSTemporaryDirectory(), "TMPDIR": NSTemporaryDirectory(),
        "BERRYDB_TEST_APP_ONLY": "1",
    ]

    private func start(
        _ sandbox: Sandbox, ssh: String, keyCount: Int = 1, askpass: SupervisorOptions.AskpassOptions? = nil
    ) throws -> Running {
        try Running(
            Self.binary, arguments: sandbox.options(ssh: ssh, keyCount: keyCount, askpass: askpass).arguments,
            environment: Self.appEnvironment)
    }

    /// Through jump hosts every server of the route signs in with its own
    /// key, all of them held by the one agent until ssh is ready.
    @Test func everyKeyOfTheRouteReachesTheAgent() throws {
        let sandbox = try Sandbox()
        let second = try sandbox.anotherKey("second")
        let supervisor = try start(sandbox, ssh: try sandbox.fakeSSH("exec /bin/sleep 600"), keyCount: 2)
        supervisor.send(key: sandbox.privateKey)
        supervisor.send(key: second.privateKey)
        _ = try supervisor.reported()
        _ = try sandbox.waitForRecordedSSH()

        let listed = try run("/usr/bin/ssh-add", ["-L"], environment: ["SSH_AUTH_SOCK": sandbox.socket])
            .split(separator: "\n").map { $0.split(separator: " ").prefix(2).joined(separator: " ") }
        #expect(listed == [sandbox.publicKey, second.publicKey])
        try supervisor.input.fileHandleForWriting.close()
        #expect(try supervisor.waitForExit() == 0)
    }

    @Test func aMissingSecondKeyStartsNothing() throws {
        let sandbox = try Sandbox()
        let supervisor = try start(sandbox, ssh: try sandbox.fakeSSH("exec /bin/sleep 600"), keyCount: 2)
        supervisor.send(key: sandbox.privateKey)
        try supervisor.input.fileHandleForWriting.close()
        #expect(try supervisor.waitForExit() == SupervisorExit.setupFailed)
        #expect(supervisor.stdout.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: sandbox.recorded.path))
    }

    @Test func theKeyReachesTheAgentAndSSHGetsAConfigAndACleanEnvironment() throws {
        let sandbox = try Sandbox()
        let supervisor = try start(sandbox, ssh: try sandbox.fakeSSH("exec /bin/sleep 600"))
        supervisor.send(key: sandbox.privateKey)
        let (agent, ssh) = try supervisor.reported()

        let recorded = try sandbox.waitForRecordedSSH()
        #expect(recorded.first == "-N -F \(sandbox.config) hop0")
        #expect(recorded.contains("PATH=/usr/bin:/bin"))
        #expect(recorded.contains("SHELL=/bin/sh"))
        #expect(!recorded.contains { $0.hasPrefix("BERRYDB_TEST_APP_ONLY") })
        #expect(!recorded.contains { $0.hasPrefix("SSH_ASKPASS") })
        #expect(!recorded.contains { $0.hasPrefix("SSH_AUTH_SOCK") })

        let listed = try run("/usr/bin/ssh-add", ["-L"], environment: ["SSH_AUTH_SOCK": sandbox.socket])
        #expect(listed.hasPrefix(sandbox.publicKey))
        #expect(isAlive(agent) && isAlive(ssh))

        // The app closing its end of the pipe, as it does on close and as
        // the kernel does when the app exits.
        try supervisor.input.fileHandleForWriting.close()
        #expect(try supervisor.waitForExit() == 0)
        #expect(!isAlive(agent) && !isAlive(ssh))
        #expect(!FileManager.default.fileExists(atPath: sandbox.socket))
    }

    /// ssh signs in with one signature and never asks the agent again
    /// (`ForwardAgent no`). Once the app reports the tunnel ready, the
    /// agent and its socket go, so no other process of the user can get a
    /// signature from the key while the tunnel stays open.
    @Test func theReadyByteEndsTheAgentAndKeepsSSH() throws {
        let sandbox = try Sandbox()
        let supervisor = try start(sandbox, ssh: try sandbox.fakeSSH("exec /bin/sleep 600"))
        supervisor.send(key: sandbox.privateKey)
        let (agent, ssh) = try supervisor.reported()
        _ = try sandbox.waitForRecordedSSH()

        supervisor.input.fileHandleForWriting.write(Data([KeyFrame.ready]))
        try waitUntil { !isAlive(agent) }
        #expect(!FileManager.default.fileExists(atPath: sandbox.socket))
        usleep(200_000)
        #expect(isAlive(ssh) && supervisor.process.isRunning)

        try supervisor.input.fileHandleForWriting.close()
        #expect(try supervisor.waitForExit() == 0)
        #expect(!isAlive(ssh))
    }

    @Test func askingSSHGetsThisExecutableAsItsAskpassProgram() throws {
        let sandbox = try Sandbox()
        let supervisor = try start(
            sandbox, ssh: try sandbox.fakeSSH("exec /bin/sleep 600"),
            askpass: .init(
                hosts: [AskpassHost(alias: "hop0", pin: AskpassTests.pinned), AskpassHost(alias: "hop1")],
                reportDirectory: sandbox.reportDirectory))
        supervisor.send(key: sandbox.privateKey)
        _ = try supervisor.reported()

        let recorded = try sandbox.waitForRecordedSSH()
        #expect(recorded.contains("SSH_ASKPASS=\(Self.binary.resolvingSymlinksInPath().path)"))
        #expect(recorded.contains("SSH_ASKPASS_REQUIRE=force"))
        #expect(recorded.contains("\(AskpassEnvironment.role)=\(AskpassEnvironment.roleValue)"))
        #expect(recorded.contains("\(AskpassEnvironment.hosts)=hop0=\(AskpassTests.pinned),hop1"))
        #expect(recorded.contains("\(AskpassEnvironment.report)=\(sandbox.reportDirectory)"))
        try supervisor.input.fileHandleForWriting.close()
        _ = try supervisor.waitForExit()
    }

    /// The app killed outright: the supervisor's parent ends while its
    /// standard input is still open, here held by the test, so only the
    /// watch on the parent's exit can notice.
    @Test func theParentDyingEndsSSHAndTheAgent() throws {
        let sandbox = try Sandbox()
        let ssh = try sandbox.fakeSSH("exec /bin/sleep 600")
        let arguments = sandbox.options(ssh: ssh).arguments.map { "'\($0)'" }.joined(separator: " ")
        // The shell is the supervisor's parent. A background command's input
        // would be /dev/null without the explicit redirection.
        let parent = try Running(
            URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "exec 3<&0; '\(Self.binary.path)' \(arguments) <&3 & wait"],
            environment: Self.appEnvironment)
        parent.send(key: sandbox.privateKey)
        let (agent, sshPID) = try parent.reported()
        #expect(isAlive(agent) && isAlive(sshPID))

        kill(parent.process.processIdentifier, SIGKILL)
        try waitUntil(seconds: 10) { !isAlive(agent) && !isAlive(sshPID) }
        try waitUntil { !FileManager.default.fileExists(atPath: sandbox.socket) }
        try parent.input.fileHandleForWriting.close()
    }

    /// The supervisor killed with SIGKILL cannot end its children, and in
    /// the sandbox a later launch of the app cannot signal them either.
    /// They are in a process group with a stopped member, so the kernel
    /// hangs them up when the supervisor's exit orphans the group.
    @Test func theSupervisorKilledOutrightLeavesNothingRunning() throws {
        let sandbox = try Sandbox()
        let supervisor = try start(sandbox, ssh: try sandbox.fakeSSH("exec /bin/sleep 600"))
        supervisor.send(key: sandbox.privateKey)
        let (agent, ssh) = try supervisor.reported()
        let sentinel = try supervisor.reportedSentinel()
        #expect(isStopped(sentinel))
        #expect(getpgid(agent) == sentinel && getpgid(ssh) == sentinel)

        kill(supervisor.process.processIdentifier, SIGKILL)
        try waitUntil(seconds: 10) { !isAlive(agent) && !isAlive(ssh) && !isAlive(sentinel) }
        try waitUntil { !FileManager.default.fileExists(atPath: sandbox.socket) }
    }

    /// The app and the supervisor killed together, as by `killall -9` or
    /// the system reclaiming memory: nothing is left to notice the parent's
    /// exit.
    @Test func theSupervisorAndItsParentKilledTogetherLeaveNothingRunning() throws {
        let sandbox = try Sandbox()
        let ssh = try sandbox.fakeSSH("exec /bin/sleep 600")
        let arguments = sandbox.options(ssh: ssh).arguments.map { "'\($0)'" }.joined(separator: " ")
        let parent = try Running(
            URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "exec 3<&0; '\(Self.binary.path)' \(arguments) <&3 & echo \"supervisor $!\"; wait"],
            environment: Self.appEnvironment)
        parent.send(key: sandbox.privateKey)
        let (agent, sshPID) = try parent.reported()
        let sentinel = try parent.reportedSentinel()
        let line = try #require(parent.stdout.split(separator: "\n").first { $0.hasPrefix("supervisor ") })
        let supervisorPID = try #require(pid_t(line.dropFirst("supervisor ".count)))

        kill(supervisorPID, SIGKILL)
        kill(parent.process.processIdentifier, SIGKILL)
        try waitUntil(seconds: 10) { !isAlive(agent) && !isAlive(sshPID) && !isAlive(sentinel) }
        try parent.input.fileHandleForWriting.close()
    }

    @Test func aNormalEndAlsoEndsTheStoppedGroupMember() throws {
        let sandbox = try Sandbox()
        let supervisor = try start(sandbox, ssh: try sandbox.fakeSSH("exec /bin/sleep 600"))
        supervisor.send(key: sandbox.privateKey)
        _ = try supervisor.reported()
        let sentinel = try supervisor.reportedSentinel()
        try supervisor.input.fileHandleForWriting.close()
        #expect(try supervisor.waitForExit() == 0)
        #expect(!isAlive(sentinel))
    }

    @Test func sshFailingEndsTheAgentAndPassesOnItsStatusAndErrors() throws {
        let sandbox = try Sandbox()
        let supervisor = try start(
            sandbox, ssh: try sandbox.fakeSSH("echo 'Permission denied (publickey).' >&2; exit 255"))
        supervisor.send(key: sandbox.privateKey)
        let (agent, _) = try supervisor.reported()

        #expect(try supervisor.waitForExit() == 255)
        #expect(supervisor.stderr.contains("Permission denied (publickey)."))
        #expect(!isAlive(agent))
        #expect(!FileManager.default.fileExists(atPath: sandbox.socket))
    }

    @Test func sshEndingOnASignalIsReportedAsAShellWould() throws {
        let sandbox = try Sandbox()
        let supervisor = try start(sandbox, ssh: try sandbox.fakeSSH("kill -KILL $$"))
        supervisor.send(key: sandbox.privateKey)
        #expect(try supervisor.waitForExit() == 128 + SIGKILL)
    }

    @Test func noKeyStartsNothing() throws {
        let sandbox = try Sandbox()
        let supervisor = try start(sandbox, ssh: try sandbox.fakeSSH("exec /bin/sleep 600"))
        try supervisor.input.fileHandleForWriting.close()

        #expect(try supervisor.waitForExit() == SupervisorExit.setupFailed)
        #expect(supervisor.stdout.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: sandbox.recorded.path))
    }

    @Test func aKeySSHAddRefusesEndsTheAgentBeforeSSHStarts() throws {
        let sandbox = try Sandbox()
        let supervisor = try start(sandbox, ssh: try sandbox.fakeSSH("exec /bin/sleep 600"))
        supervisor.send(key: Data("not a key\n".utf8))

        #expect(try supervisor.waitForExit() == SupervisorExit.setupFailed)
        #expect(supervisor.stderr.contains("ssh-add could not load the key"))
        let agent = try #require(
            supervisor.stdout.split(separator: "\n").compactMap(ChildReport.init(line:)).first { $0.role == .agent })
        #expect(!isAlive(agent.pid))
        #expect(!FileManager.default.fileExists(atPath: sandbox.recorded.path))
    }

    @Test func aTerminationSignalEndsEverything() throws {
        let sandbox = try Sandbox()
        let supervisor = try start(sandbox, ssh: try sandbox.fakeSSH("exec /bin/sleep 600"))
        supervisor.send(key: sandbox.privateKey)
        let (agent, ssh) = try supervisor.reported()

        supervisor.process.terminate()
        #expect(try supervisor.waitForExit() == 0)
        #expect(!isAlive(agent) && !isAlive(ssh))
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
        #expect(try String(contentsOfFile: sandbox.report, encoding: .utf8) == Self.presented + "\n")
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
        let options = SupervisorOptions(
            configPath: "/c", alias: "hop1", keyCount: 2, agentSocketPath: "/a", keyLifetimeSeconds: 120,
            askpass: askpass)
        #expect(SupervisorOptions(arguments: options.arguments) == options)
    }

    @Test func anythingElseIsRefused() {
        let valid = SupervisorOptions(
            configPath: "/c", alias: "hop0", agentSocketPath: "/a", keyLifetimeSeconds: 120, askpass: nil
        ).arguments
        #expect(SupervisorOptions(arguments: []) == nil)
        #expect(SupervisorOptions(arguments: ["run"] + valid.dropFirst()) == nil)
        #expect(SupervisorOptions(arguments: valid + ["--extra", "1"]) == nil)
        #expect(SupervisorOptions(arguments: valid + ["--askpass-hosts", "hop0"]) == nil)
        #expect(SupervisorOptions(arguments: valid + ["--askpass-report", "/r", "--askpass-hosts", "../x"]) == nil)
        #expect(SupervisorOptions(arguments: valid.map { $0 == "1" ? "0" : $0 }) == nil)
        #expect(SupervisorOptions(arguments: valid.map { $0 == "1" ? "17" : $0 }) == nil)
        #expect(SupervisorOptions(arguments: Array(valid.dropLast())) == nil)
        #expect(SupervisorOptions(arguments: valid.map { $0 == "120" ? "0" : $0 }) == nil)
    }

    @Test func aReportLineNamesTheRoleAndPID() {
        #expect(ChildReport(line: "agent 123") == ChildReport(role: .agent, pid: 123))
        #expect(ChildReport(line: ChildReport(role: .ssh, pid: 9).line.dropLast()) == ChildReport(role: .ssh, pid: 9))
        #expect(ChildReport(line: "ssh 1") == nil)
        #expect(ChildReport(line: "shell 12") == nil)
        #expect(ChildReport(line: "ssh 12 13") == nil)
    }

    @Test func theKeyFrameHeaderHoldsTheLength() {
        #expect(KeyFrame.length(header: KeyFrame.header(length: 70000)) == 70000)
        #expect(KeyFrame.length(header: [0, 0, 0, 0]) == nil)
        #expect(KeyFrame.length(header: [0, 0x10, 0, 1]) == nil)
    }
}

/// Text read from a pipe on another thread.
final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()

    func append(_ data: Data) { lock.withLock { bytes += data } }
    var text: String { lock.withLock { String(decoding: bytes, as: UTF8.self) } }
}

struct Timeout: Error {}

/// Polls `condition` every 20 ms.
func waitUntil(seconds: Double = 5, _ condition: () throws -> Bool) throws {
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
