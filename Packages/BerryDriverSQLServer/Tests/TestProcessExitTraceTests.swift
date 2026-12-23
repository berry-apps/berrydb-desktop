import Foundation
import Testing

/// What `BrokenPipeGuard.c` says of a test process that something other than
/// the test library ended. `SQLServerProbe` links it as every test bundle
/// does. That it is silent about an ordinary end is checked by
/// `SQLServerLostConnectionTests`, which compares everything the probe prints.
@Suite("Test process exit trace", .serialized)
struct TestProcessExitTraceTests {
    /// Runs the probe with a trace file of its own.
    private func run(
        _ steps: [String], ignoring: Int32? = nil
    ) async throws -> (output: String, status: Int32, trace: String) {
        let trace = FileManager.default.temporaryDirectory.appendingPathComponent("exit-trace-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: trace) }
        let (output, status) = try await SQLServerLostConnectionTests.output(
            of: steps, trace: trace, ignoring: ignoring
        )
        return (output, status, (try? String(contentsOf: trace, encoding: .utf8)) ?? "")
    }

    @Test func aLibraryThatCallsExitIsNamed() async throws {
        let ended = try await run(["open=1", "handler=default", "open=1"])
        #expect(ended.status == 1)
        #expect(!ended.output.hasSuffix("end\n"))
        #expect(ended.trace.contains("exit() was called by libsybdb"), "\(ended.trace)")
        #expect(ended.trace.contains("dbopen"), "the stack names the call: \(ended.trace)")
        #expect(ended.output.contains(ended.trace))
    }

    @Test(arguments: [SIGTERM, SIGINT])
    func aSignalIsNamedWithItsSender(number: Int32) async throws {
        let ended = try await run(["signal=\(number)"])
        #expect(ended.status == -number, "the signal still ends the process")
        #expect(ended.trace.contains("ended early by signal \(number) from process "), "\(ended.trace)")
        #expect(ended.output.contains(ended.trace))
    }

    /// Reporting must not end a process that would have gone on.
    @Test(arguments: [SIGTERM, SIGINT])
    func anIgnoredSignalStaysIgnored(number: Int32) async throws {
        let went = try await run(["signal=\(number)"], ignoring: number)
        #expect(went.status == 0)
        #expect(went.output == "signal|ok|\nend\n")
        #expect(went.trace == "")
    }

    /// Without steps the probe returns from `main`, with one it calls exit().
    @Test(arguments: [[], ["login-seconds=1"]])
    func anOrdinaryEndIsNotReported(steps: [String]) async throws {
        let ended = try await run(steps)
        #expect(ended.status == 0)
        #expect(ended.output.hasSuffix("end\n"))
        #expect(ended.trace == "")
    }
}
