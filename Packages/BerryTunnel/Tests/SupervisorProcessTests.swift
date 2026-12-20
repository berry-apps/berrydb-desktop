import BerrySSHSupervisorCore
import Darwin
import Foundation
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
        func start(supervising ssh: Bool = false) throws -> SupervisorProcess {
            let options = SupervisorOptions(
                sshPath: path.path, configPath: directory.appendingPathComponent("config").path, alias: "hop0",
                askpass: nil)
            let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            defer { close(socket) }
            return try SupervisorProcess.start(
                ssh ? SystemSSHEngineTests.supervisor : path, options: options, log: log, directory: directory.path,
                descriptors: [socket])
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
        /// reported or 10 seconds pass. The supervisor is this process's
        /// child: `WNOWAIT` looks at its exit without reaping it, and
        /// `waitid` failing while no exit is reported means it was reaped.
        static func run(on process: SupervisorProcess) -> ExitWatch {
            var watch = ExitWatch()
            let deadline = Date().addingTimeInterval(10)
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
        let process = try script.start(supervising: true)
        _ = try await process.waitForProcessGroup(timeout: .seconds(5))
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
    /// reports once the agent sockets listen.
    @Test func theProcessGroupIsTheReportedStoppedMember() async throws {
        let script = try Script("exec /bin/sleep 600")
        let process = try script.start(supervising: true)
        let group = try await process.waitForProcessGroup(timeout: .seconds(5))
        let sentinel = try #require(script.log.entries().map(\.process).first { $0.path == "/bin/sleep" })
        #expect(group == sentinel.pid)
        await process.stop()
    }

    @Test func aSupervisorThatExitsBeforeReportingAGroupFailsTheWait() async throws {
        let script = try Script("exit 3")
        let process = try script.start()
        await #expect(throws: SupervisorProcess.Failure.self) {
            _ = try await process.waitForProcessGroup(timeout: .seconds(5))
        }
        await process.stop()
    }
}
