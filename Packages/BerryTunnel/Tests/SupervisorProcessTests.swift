import BerrySSHSupervisorCore
import Darwin
import Foundation
import NIOConcurrencyHelpers
import Testing

@testable import BerryTunnel

/// `SupervisorProcess` with a shell script in place of the supervisor, for
/// what the app does around the supervisor's exit.
@Suite("Supervisor process", .serialized)
struct SupervisorProcessTests {
    final class Script {
        let directory: URL
        let path: URL
        var log: SystemSSHProcessLog { SystemSSHProcessLog(fileURL: directory.appendingPathComponent("log")) }

        init(_ body: String) throws {
            directory = URL(fileURLWithPath: "/tmp/bsp-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            path = directory.appendingPathComponent("supervisor")
            try "#!/bin/sh\n\(body)\n".write(to: path, atomically: true, encoding: .utf8)
            chmod(path.path, 0o755)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        var agentSocket: String { directory.appendingPathComponent("a0").path }

        /// Starts this script, or with `ssh` the real supervisor, which binds
        /// an agent socket in the script's folder and runs the script as its
        /// ssh.
        func start(
            supervising ssh: Bool = false, onProcessGroup: @escaping @Sendable (pid_t) -> Void = { _ in }
        ) throws -> SupervisorProcess {
            let options = SupervisorOptions(
                sshPath: path.path, configPath: directory.appendingPathComponent("config").path, alias: "hop0",
                askpass: nil)
            let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            defer { close(socket) }
            return try SupervisorProcess.start(
                ssh ? SystemSSHEngineTests.supervisor : path, options: options, log: log, directory: directory.path,
                descriptors: [socket], onProcessGroup: onProcessGroup)
        }

        /// Starts this script under the real supervisor, with the process
        /// group it hands over and the name of the thread it was handed
        /// over on, or nil when none comes within 150 seconds. The wait
        /// runs on a thread of its own, so it needs no thread of the
        /// concurrency pool to see the group arrive.
        func startReportingGroup() async throws -> (process: SupervisorProcess, group: pid_t?, thread: String?) {
            let reported = DispatchSemaphore(value: 0)
            let group = NIOLockedValueBox<(pid: pid_t, thread: String?)?>(nil)
            let process = try start(supervising: true) { pid in
                let thread = Thread.current.name
                group.withLockedValue { $0 = (pid, thread) }
                reported.signal()
            }
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                Thread.detachNewThread {
                    _ = reported.wait(timeout: .now() + 240)
                    done.resume()
                }
            }
            let handedOver = group.withLockedValue { $0 }
            return (process, handedOver?.pid, handedOver?.thread)
        }
    }

    /// The supervisor's exit is reported only after its standard error
    /// ends, here up to two seconds later, since a child of the script
    /// holds it. Until then `stop` may still signal the supervisor's
    /// process group, so its PID must not be free for the system to reuse:
    /// the supervisor stays unreaped, a zombie.
    ///
    /// The window lasts about two seconds, so the watch runs on a thread of
    /// its own: a poll that slept on the shared concurrency pool missed the
    /// window whenever a full run kept every pool thread busy for longer.
    @Test func theSupervisorsPIDStaysTakenUntilItsExitIsReported() async throws {
        let script = try Script("/bin/sleep 3 >/dev/null </dev/null &\nexit 0")
        let process = try script.start()
        let watch = await withCheckedContinuation { (done: CheckedContinuation<ExitWatch, Never>) in
            Thread.detachNewThread { done.resume(returning: ExitWatch.run(on: process)) }
        }
        #expect(!watch.reapedBeforeReport, "the supervisor was reaped before its exit was reported")
        #expect(watch.sawExitedButUnreported)
        await process.stop()
        #expect(process.exitStatus == 0)
    }

    /// What a watch of the supervisor's PID saw between its exit and the
    /// report of that exit.
    struct ExitWatch: Sendable {
        var sawExitedButUnreported = false
        var reapedBeforeReport = false

        /// Polls every 20 ms, on the calling thread, until the exit is
        /// reported or 150 seconds pass. The supervisor is this process's
        /// child: `WNOWAIT` looks at its exit without reaping it, and
        /// `waitid` failing while no exit is reported means it was reaped.
        static func run(on process: SupervisorProcess) -> ExitWatch {
            var watch = ExitWatch()
            let deadline = Date().addingTimeInterval(150)
            while process.exitStatus == nil && Date() < deadline {
                var info = siginfo_t()
                let found = waitid(P_PID, id_t(process.pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0
                if found && info.si_pid == process.pid { watch.sawExitedButUnreported = true }
                if process.exitStatus == nil && !found {
                    watch.reapedBeforeReport = true
                    break
                }
                usleep(20_000)
            }
            return watch
        }
    }

    /// A connect the user cancels closes the transport from a cancelled
    /// task. The supervisor still gets its time to end ssh and remove the
    /// agent socket's file, rather than SIGKILL at once.
    @Test func stoppingFromACancelledTaskStillLetsTheSupervisorFinish() async throws {
        let script = try Script("exec /bin/sleep 600")
        let (process, group, _) = try await script.startReportingGroup()
        try #require(group != nil)
        try #require(FileManager.default.fileExists(atPath: script.agentSocket))

        let stopping = Task {
            while !Task.isCancelled { await Task.yield() }
            await process.stop()
        }
        stopping.cancel()
        await stopping.value

        #expect(process.exitStatus == 0)
        #expect(!FileManager.default.fileExists(atPath: script.agentSocket))
    }

    /// The process group is the stopped member's, which the supervisor
    /// reports once the agent sockets listen. It is handed over from the
    /// thread that reads the report, with no task awaiting it, so the agent
    /// serves ssh even while every thread of the concurrency pool is busy
    /// and the connecting task waits for one: a full test run on a
    /// three-core machine kept the pool busy for over 40 seconds.
    @Test func theProcessGroupIsTheReportedStoppedMemberHandedOverWithNoTaskWaiting() async throws {
        let script = try Script("exec /bin/sleep 600")
        let (process, group, thread) = try await script.startReportingGroup()
        let sentinel = try #require(script.log.entries().map(\.process).first { $0.path == "/bin/sleep" })
        #expect(group == sentinel.pid)
        #expect(thread == "berrydb-ssh-supervisor output")
        await process.stop()
    }

    /// A wait that resumes only after its deadline, as a task does when
    /// every thread of the concurrency pool is busy, still finds ssh
    /// listening rather than reporting a timeout.
    @Test func aWaitResumedAfterItsDeadlineStillFindsTheSocket() async throws {
        // Ends when its input closes, so stop() returns at once, and a
        // failed requirement that skips stop() leaves nothing running once
        // the test process exits.
        let script = try Script("exec /bin/cat >/dev/null")
        let process = try script.start()
        let path = script.directory.appendingPathComponent("f").path
        let listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0 && listen(listener, 1) == 0)

        try await process.waitUntilListening(onSocket: path, timeout: .zero)
        await process.stop()
    }

    @Test func aSupervisorThatExitsBeforeReportingAGroupHandsNoneOverAndFailsTheWait() async throws {
        let script = try Script("exit 3")
        let handedOver = NIOLockedValueBox(false)
        let process = try script.start { _ in handedOver.withLockedValue { $0 = true } }
        await #expect(throws: SupervisorProcess.Failure.self) {
            try await process.waitUntilListening(
                onSocket: script.directory.appendingPathComponent("f").path, timeout: .seconds(240))
        }
        #expect(!handedOver.withLockedValue { $0 })
        await process.stop()
    }

    /// The callback holds the agent, with its decoded keys. A supervisor
    /// that exits before it reports a group never calls it, and the
    /// process object can outlive the exit, so the exit releases it.
    @Test func aSupervisorThatExitsBeforeReportingAGroupReleasesTheCallback() async throws {
        final class Held: Sendable {}
        let script = try Script("exit 3")
        weak var held: Held?
        let process: SupervisorProcess
        do {
            let object = Held()
            held = object
            process = try script.start { _ in _ = object }
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            process.onExit { done.resume() }
        }
        #expect(held == nil, "the callback outlived the supervisor's exit")
        await process.stop()
    }
}
