import BerryDriverKit
import CFreeTDS
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// What a failed login and a lost connection report, without a server.
/// DB-Library answers both by ending the process unless the driver's error
/// handler is installed, so the driver runs in `SQLServerProbe`, a process of
/// its own, against `TDSStubServer`.
@Suite("SQL Server lost connection without a server", .serialized)
struct SQLServerLostConnectionTests {
    private final class Here {}

    /// The probe built with the test bundle, in the same products directory.
    private static let probe = Bundle(for: Here.self).bundleURL.deletingLastPathComponent()
        .appendingPathComponent("SQLServerProbe")

    /// The port of a service no one runs any more (tcpmux), below the ones a
    /// test can be given.
    private static let closedPort = 1

    /// One line of the probe.
    struct Step: Equatable {
        let name: String
        let outcome: String
        let text: String
    }

    /// Runs the probe to its end and expects it to get there.
    static func run(_ steps: [String], environment: [String: String] = [:]) async throws -> [Step] {
        let (output, status) = try await output(of: steps, environment: environment)
        let lines = output.split(separator: "\n").map(String.init)
        #expect(status == 0, "the probe ended with status \(status) after: \(output)")
        #expect(lines.last == "end", "the probe ended early: \(output)")
        return lines.dropLast().map { line in
            let parts = line.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            return Step(name: parts[0], outcome: parts.count > 1 ? parts[1] : "", text: parts.count > 2 ? parts[2] : "")
        }
    }

    /// Everything the probe printed, and its exit status, that of a signal
    /// made negative. A probe that hangs is killed after a minute. Its end is
    /// written to `trace` and not to the trace of this test run. It starts
    /// with the signal `ignoring` ignored, as a shell without job control
    /// starts a background command.
    static func output(
        of arguments: [String], trace: URL? = nil, ignoring: Int32? = nil, environment: [String: String] = [:]
    ) async throws -> (String, Int32) {
        try await withCheckedThrowingContinuation { continuation in
            // Reading to the end of a pipe blocks the thread.
            Thread.detachNewThread {
                let process = Process()
                process.executableURL = probe
                process.arguments = arguments
                if let ignoring {
                    process.executableURL = URL(fileURLWithPath: "/bin/sh")
                    process.arguments = ["-c", "trap '' \(ignoring); exec \"$0\" \"$@\"", probe.path] + arguments
                }
                process.environment = ProcessInfo.processInfo.environment
                    .merging(["BERRYDB_EXIT_TRACE": trace?.path ?? ""]) { $1 }
                    .merging(environment) { $1 }
                process.standardInput = FileHandle.nullDevice
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe
                do { try process.run() } catch { return continuation.resume(throwing: error) }
                let deadline = DispatchWorkItem { kill(process.processIdentifier, SIGKILL) }
                DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: deadline)
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                deadline.cancel()
                let status = process.terminationReason == .exit ? process.terminationStatus : -process.terminationStatus
                continuation.resume(returning: (String(decoding: data, as: UTF8.self), status))
            }
        }
    }

    // MARK: - The handlers

    /// `dbinit()` puts DB-Library's own error handler back. Each check
    /// installs the driver's again, so a failure here does not end the
    /// process in the login below.
    @Test func theDriversHandlersAreInstalledAndStay() async throws {
        func expectHandlers(_ moment: String) {
            let error = dberrhandle(sqlServerErrorHandler)
            let message = dbmsghandle(sqlServerMessageHandler)
            #expect(Self.address(error) == Self.address(sqlServerErrorHandler), "error handler \(moment)")
            #expect(Self.address(message) == Self.address(sqlServerMessageHandler), "message handler \(moment)")
        }
        try await SQLServerRuntime.shared.prepare()
        expectHandlers("after the set-up")
        let closed = ConnectionConfig(driver: .sqlserver, name: "closed", host: "127.0.0.1", port: Self.closedPort)
        let target = try SQLServerTarget(closed)
        for attempt in 1...2 {
            await #expect(throws: DriverError.self) {
                _ = try await SQLServerRuntime.shared.open(
                    target, username: "sa", password: "", appName: "test"
                )
            }
            expectHandlers("after login \(attempt)")
        }
    }

    private static func address<Function>(_ function: Function?) -> UnsafeRawPointer? {
        function.map { unsafeBitCast($0, to: UnsafeRawPointer.self) }
    }

    // MARK: - Logins

    @Test func aClosedPortFailsTheLogin() async throws {
        // Twice, since the handler has to outlive the first login.
        let steps = try await Self.run(["open=\(Self.closedPort)", "open=\(Self.closedPort)"])
        #expect(steps.map(\.outcome) == ["connectionFailed", "connectionFailed"])
        for step in steps { #expect(step.text.hasPrefix("Unable to connect")) }
    }

    @Test func aServerThatHangsUpFailsTheLogin() async throws {
        let stub = try TDSStubServer(login: .dropped)
        defer { stub.stop() }
        let steps = try await Self.run(["open=\(stub.port)"])
        #expect(steps.map(\.outcome) == ["connectionFailed"])
        // A close before the client has written can also reset it.
        #expect(Self.isLoss(steps.first?.text), "\(steps)")
    }

    /// The server's reason, not DB-Library's "TDS server connection failed",
    /// which follows it.
    @Test func aRefusedLoginGivesTheServersReason() async throws {
        let stub = try TDSStubServer(login: .refused)
        defer { stub.stop() }
        let steps = try await Self.run(["open=\(stub.port)"])
        #expect(steps == [Step(name: "open", outcome: "connectionFailed", text: TDSStubServer.refusal)])
    }

    /// The closed port only makes the driver set its own bound first.
    @Test func aServerThatNeverAnswersTimesTheLoginOut() async throws {
        let stub = try TDSStubServer(login: .silent)
        defer { stub.stop() }
        let steps = try await Self.run(["open=\(Self.closedPort)", "login-seconds=1", "open=\(stub.port)"])
        #expect(steps.map(\.outcome) == ["connectionFailed", "ok", "connectionFailed"])
        #expect(steps.last?.text.contains("timed out") == true, "\(steps)")
    }

    /// The number of the session stays unknown, and the connection works.
    @Test func anAnswerWithTooFewColumnsLeavesTheSessionUnknown() async throws {
        let stub = try TDSStubServer(answersSessionShort: true)
        defer { stub.stop() }
        let steps = try await Self.run(["open=\(stub.port)", "run=SELECT 1"])
        #expect(steps.map(\.outcome) == ["ok", "ok"], "\(steps)")
    }

    // MARK: - Statements

    /// A refused statement keeps the server's words and the connection.
    @Test func aFailedStatementKeepsTheServersMessage() async throws {
        let steps = try await statements("SELECT berry_fail", "SELECT 1")
        #expect(steps == [
            Step(name: "run", outcome: "queryFailed", text: TDSStubServer.missingObject),
            Step(name: "run", outcome: "ok", text: ""),
        ])
    }

    /// The connection ends in place of the answer, or in the middle of it.
    /// The driver sends nothing on it afterwards.
    @Test(arguments: [TDSStubServer.Order.close, .reset, .rowThenClose, .noticeThenClose])
    func aConnectionThatEndsDuringAStatementIsReported(order: TDSStubServer.Order) async throws {
        let steps = try await statements("SELECT \(order.rawValue)", "SELECT 1")
        #expect(steps.first?.outcome == "connectionLost")
        #expect(Self.isLoss(steps.first?.text), "\(steps)")
        #expect(steps.last == Step(name: "run", outcome: "notConnected", text: ""))
    }

    /// What the server said before it hung up is why it did. With `kill` and
    /// `rowThenKill` the answer is complete, and only the severity of the
    /// error tells that the session has ended.
    @Test(arguments: [TDSStubServer.Order.errorThenClose, .kill, .rowThenKill])
    func theServersLastWordsAreKept(order: TDSStubServer.Order) async throws {
        let steps = try await statements("SELECT \(order.rawValue)", "SELECT 1")
        #expect(steps.first == Step(name: "run", outcome: "connectionLost", text: TDSStubServer.killed))
        #expect(steps.last == Step(name: "run", outcome: "notConnected", text: ""))
    }

    /// The first failure is the one reported, and the end of the session after
    /// it is not missed.
    @Test func aSessionThatEndsAfterAFailedStatementIsLost() async throws {
        let steps = try await statements("SELECT \(TDSStubServer.Order.failThenKill.rawValue)", "SELECT 1")
        #expect(steps.first == Step(name: "run", outcome: "connectionLost", text: TDSStubServer.missingObject))
        #expect(steps.last == Step(name: "run", outcome: "notConnected", text: ""))
    }

    /// The next statement finds out.
    @Test func aConnectionThatEndsWhileIdleIsReported() async throws {
        let steps = try await statements("SELECT \(TDSStubServer.Order.answerThenClose.rawValue)", "SELECT 1", "SELECT 2")
        #expect(steps.map(\.outcome) == ["ok", "connectionLost", "notConnected"])
        #expect(steps.dropFirst().first.map { Self.isLoss($0.text) } == true, "\(steps)")
        #expect(steps.last == Step(name: "run", outcome: "notConnected", text: ""))
    }

    /// Runs the statements on one connection, and gives their lines.
    private func statements(_ sql: String...) async throws -> [Step] {
        let stub = try TDSStubServer()
        defer { stub.stop() }
        let steps = try await Self.run(["open=\(stub.port)"] + sql.map { "run=\($0)" })
        #expect(steps.first == Step(name: "open", outcome: "ok", text: ""))
        return Array(steps.dropFirst())
    }

    /// The texts of FreeTDS for a connection that ended. Which of them it is
    /// depends on whether the end arrives as a FIN or a RST, and before or
    /// after the client's next write.
    private static func isLoss(_ text: String?) -> Bool {
        guard let text else { return false }
        return ["Unexpected EOF from the server", "Read from the server failed", "Write to the server failed"]
            .contains { text.hasPrefix($0) }
    }
}

/// Which of several messages of one command is the one to show.
@Suite("SQL Server error box")
struct SQLServerErrorBoxTests {
    private let box = SQLServerErrorBox()
    private let handle = OpaquePointer(bitPattern: 0x1000)!

    private func library(_ text: String, on dbproc: OpaquePointer?, isConsequence: Bool = false) {
        box.recordLibrary(dbproc: dbproc, message: text, isConsequence: isConsequence)
    }

    private func server(_ text: String, severity: Int32, number: Int32 = 50000, on dbproc: OpaquePointer?) {
        box.recordServer(dbproc: dbproc, message: text, severity: severity, number: number)
    }

    @Test func aServerErrorOutlastsTheLibrarysText() {
        box.register(dbproc: handle)
        server("refused", severity: 16, on: handle)
        library("Unexpected EOF", on: handle)
        #expect(box.take(dbproc: handle)?.text == "refused")
        // Taken with the message, so the next one is not held back.
        library("Unexpected EOF", on: handle)
        #expect(box.take(dbproc: handle)?.text == "Unexpected EOF")
        server("refused", severity: 16, on: handle)
        box.clear(dbproc: handle)
        library("Unexpected EOF", on: handle)
        #expect(box.take(dbproc: handle)?.text == "Unexpected EOF")
    }

    /// The last message of a foreign key to a missing table is only "See
    /// previous errors".
    @Test func theFirstErrorOfTheServerIsKept() {
        box.register(dbproc: handle)
        server("invalid table", severity: 16, number: 1767, on: handle)
        server("See previous errors.", severity: 16, number: 1750, on: handle)
        #expect(box.take(dbproc: handle)?.number == 1750)
        #expect(box.takeServerError(dbproc: handle)?.number == 1767)
        #expect(box.takeServerError(dbproc: handle) == nil)
    }

    @Test(arguments: [
        (102, "Incorrect syntax near ')'.", .word(")", line: 3)), (102, "Incorrect syntax near '''.", .word("'", line: 3)),
        (207, "Invalid column name 'nmae'.", .name("nmae", line: 3)), (8134, "Divide by 'zero'.", .word("", line: 3)),
    ] as [(Int32, String, ErrorPlace)])
    func aMessageLeadsToItsPlace(number: Int32, message: String, place: ErrorPlace) {
        #expect(sqlServerPlace(of: number, in: message, line: 3) == place)
        #expect(sqlServerPlace(of: number, in: message, line: 0) == nil)
    }

    /// A wait for a lock that ran out is a limit of the server; a deadlock is not.
    @Test(arguments: [(1222, true), (1205, false)] as [(Int32, Bool)])
    func aLockWaitThatRanOutIsAStop(number: Int32, isStop: Bool) {
        let handle = OpaquePointer(bitPattern: 0x2000 + Int(number))!
        SQLServerErrorBox.shared.register(dbproc: handle)
        let text = strdup("Lock request time out period exceeded.")
        defer {
            free(text)
            SQLServerErrorBox.shared.forget(dbproc: handle)
        }
        _ = sqlServerMessageHandler(handle, number, 1, 16, text, nil, nil, 1)
        let message = SQLServerErrorBox.shared.takeServerError(dbproc: handle)
        #expect(message?.number == number && message?.fields?.isStop == isStop)
    }

    @Test func aNoticeOfTheServerDoesNotHideAnError() {
        box.register(dbproc: handle)
        server("notice", severity: 10, on: handle)
        library("Unexpected EOF", on: handle)
        #expect(box.take(dbproc: handle)?.text == "Unexpected EOF")
    }

    /// SQL Server sends this one for a statement that worked.
    @Test func theWarningAboutNULLInAnAggregateHidesNoReason() {
        box.register(dbproc: handle)
        server("Null value is eliminated by an aggregate or other SET operation.", severity: 10, number: 8153, on: handle)
        library("DBPROCESS is dead or not enabled", on: handle, isConsequence: true)
        #expect(box.take(dbproc: handle)?.text == "DBPROCESS is dead or not enabled")
    }

    /// It holds for the connection, whatever has been read or cleared since.
    @Test func aFatalErrorEndsTheSession() {
        box.register(dbproc: handle)
        server("refused", severity: 19, on: handle)
        #expect(!box.hasEnded(dbproc: handle))
        server("killed", severity: 20, on: handle)
        #expect(box.take(dbproc: handle)?.text == "killed")
        box.clear(dbproc: handle)
        #expect(box.hasEnded(dbproc: handle))
    }

    @Test func aConsequenceDoesNotReplaceItsCause() {
        library("timed out", on: nil)
        library("connection failed", on: nil, isConsequence: true)
        #expect(box.takeLogin() == SQLServerErrorBox.LoginFailure(text: "timed out"))
        library("connection failed", on: nil, isConsequence: true)
        #expect(box.takeLogin() == SQLServerErrorBox.LoginFailure(text: "connection failed", isUnexplained: true))
    }

    /// DB-Library frees the DBPROCESS of a failed login itself, and a later
    /// one can have its address.
    @Test func aLoginAndAConnectionDoNotShareMessages() {
        library("Unable to connect", on: handle)
        box.register(dbproc: handle)
        #expect(box.take(dbproc: handle) == nil)
        #expect(box.takeLogin()?.text == "Unable to connect")

        server("refused", severity: 16, on: handle)
        #expect(box.takeLogin() == nil)
    }

    @Test func aClosedHandleLeavesNothingBehind() {
        box.register(dbproc: handle)
        server("denied", severity: 14, number: SQLServerErrorBox.Note.databasePermissionDenied.rawValue, on: handle)
        server("killed", severity: 21, on: handle)
        box.forget(dbproc: handle)
        #expect(!box.hasEnded(dbproc: handle))
        box.register(dbproc: handle)
        #expect(box.take(dbproc: handle) == nil)
        #expect(!box.hasEnded(dbproc: handle))
        #expect(!box.takeNote(.databasePermissionDenied, dbproc: handle))
    }
}
