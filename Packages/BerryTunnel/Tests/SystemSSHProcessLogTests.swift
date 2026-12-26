import Foundation
import Testing

@testable import BerryTunnel

@Suite("System ssh process log", .serialized)
final class SystemSSHProcessLogTests {
    /// One per test, removed with it.
    private let fileURL = URL(fileURLWithPath: NSTemporaryDirectory() + "ssh-processes-\(UUID().uuidString)")

    deinit { try? FileManager.default.removeItem(at: fileURL) }

    private func makeLog() -> SystemSSHProcessLog {
        SystemSSHProcessLog(fileURL: fileURL)
    }

    /// A process that stands in for ssh: it runs until killed. It holds
    /// none of this process's output, which swift test reads until every
    /// holder has closed it, since it would outlive this process.
    private func startSleeper() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["600"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    /// An app run that has ended: this process's PID with another start time.
    private var endedApp: ProcessIdentity {
        let current = ProcessIdentity.current()!
        return ProcessIdentity(pid: current.pid, start: current.start.shifted(-1), path: current.path)
    }

    private func waitForExit(_ process: Process) {
        for _ in 0..<7_500 where process.isRunning { usleep(20_000) }
    }

    @Test func identifiesARunningProcessByPIDStartTimeAndPath() throws {
        let sleeper = try startSleeper()
        defer { sleeper.terminate() }
        let identity = try #require(ProcessIdentity.of(pid: sleeper.processIdentifier))
        #expect(identity.path == "/bin/sleep")
        #expect(identity.isRunning)
        #expect(!ProcessIdentity(pid: identity.pid, start: identity.start.shifted(1), path: identity.path).isRunning)
        #expect(!ProcessIdentity(pid: identity.pid, start: identity.start, path: "/usr/bin/ssh").isRunning)
    }

    @Test func aProcessLeftByAnEndedRunIsEnded() throws {
        let log = makeLog()
        let sleeper = try startSleeper()
        defer { sleeper.terminate() }
        let child = try #require(ProcessIdentity.of(pid: sleeper.processIdentifier))
        log.add(child, owner: endedApp)

        let ended = log.endProcessesOfEndedRuns()
        waitForExit(sleeper)
        #expect(ended == [child])
        #expect(!sleeper.isRunning)
        #expect(log.entries().isEmpty)
    }

    @Test func aProcessOfARunningAppIsLeftAlone() throws {
        let log = makeLog()
        let sleeper = try startSleeper()
        defer { sleeper.terminate() }
        let child = try #require(ProcessIdentity.of(pid: sleeper.processIdentifier))
        log.add(child, owner: ProcessIdentity.current()!)

        #expect(log.endProcessesOfEndedRuns().isEmpty)
        #expect(sleeper.isRunning)
        #expect(log.entries().count == 1)
    }

    /// The PID has been reused, or the recorded process ended and another
    /// took its number: the start time or the path differs.
    @Test func aPIDNowHeldByAnotherProcessIsNotSignalled() throws {
        let log = makeLog()
        let sleeper = try startSleeper()
        defer { sleeper.terminate() }
        let actual = try #require(ProcessIdentity.of(pid: sleeper.processIdentifier))
        log.add(ProcessIdentity(pid: actual.pid, start: actual.start.shifted(-5), path: actual.path), owner: endedApp)
        log.add(ProcessIdentity(pid: actual.pid, start: actual.start, path: "/usr/bin/ssh"), owner: endedApp)

        #expect(log.endProcessesOfEndedRuns().isEmpty)
        #expect(sleeper.isRunning)
        #expect(log.entries().isEmpty)
    }

    @Test func removingAProcessForgetsIt() throws {
        let log = makeLog()
        let owner = ProcessIdentity.current()!
        let first = ProcessIdentity(pid: 4001, start: .init(seconds: 1, microseconds: 2), path: "/usr/bin/ssh")
        let second = ProcessIdentity(pid: 4002, start: .init(seconds: 3, microseconds: 4), path: "/usr/bin/ssh-agent")
        log.add(first, owner: owner)
        log.add(second, owner: owner)
        log.remove([first])
        #expect(log.entries().map(\.process) == [second])
    }

    @Test func linesThatDoNotParseAreDropped() throws {
        let log = makeLog()
        try "garbage\n1\t2\n\t\t\t\t\n".write(to: log.fileURL, atomically: true, encoding: .utf8)
        log.add(ProcessIdentity(pid: 4001, start: .init(seconds: 1, microseconds: 2), path: "/usr/bin/ssh"),
                owner: ProcessIdentity.current()!)
        #expect(log.entries().count == 1)
        #expect(log.endProcessesOfEndedRuns().isEmpty)
    }
}

extension ProcessIdentity.Start {
    func shifted(_ seconds: Int) -> Self { .init(seconds: UInt64(Int(self.seconds) + seconds), microseconds: microseconds) }
}
