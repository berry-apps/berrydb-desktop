import AppKit
import BerryCore
import BerryDriverKit
import BerryKeyValueKit
import Foundation
import SwiftUI
import Testing

@testable import BerryUI

/// A server that answers from a script, on as many channels as are opened.
/// A command in `held` waits until its channel is closed.
final class FakeKeyChannels: @unchecked Sendable {
    private let lock = NSLock()
    private var sentCommands: [String] = []
    private var openedDatabases: [Int] = []
    private var replies: [String: KeyValueReply] = [:]
    private var failures: [String: any Error] = [:]
    private var held: Set<String> = []
    private var databases = 16
    private var behindReply: (@MainActor @Sendable () -> Void)?

    var sent: [String] { lock.withLock { sentCommands } }
    var opened: [Int] { lock.withLock { openedDatabases } }

    func answer(_ command: String, _ reply: KeyValueReply) { lock.withLock { replies[command] = reply; failures[command] = nil } }
    /// Runs once the server has answered, before the app has the reply.
    func runBehindReply(_ action: (@MainActor @Sendable () -> Void)?) { lock.withLock { behindReply = action } }
    func fail(_ command: String, _ error: any Error) { lock.withLock { failures[command] = error } }
    func hold(_ command: String) { lock.withLock { _ = held.insert(command) } }
    /// As after a restart with fewer databases.
    func keepDatabases(_ count: Int) { lock.withLock { databases = count } }

    func open(_ database: Int) throws -> any KeyValueChannel {
        try lock.withLock {
            guard database < databases else { throw KeyValueServerError(message: "ERR DB index is out of range") }
            openedDatabases.append(database)
        }
        return Channel(server: self)
    }

    private func reply(to command: String) throws -> (reply: KeyValueReply, isHeld: Bool) {
        try lock.withLock {
            sentCommands.append(command)
            if let failure = failures[command] { throw failure }
            return (replies[command] ?? .status("OK"), held.contains(command))
        }
    }

    private final class Channel: KeyValueChannel {
        let server: FakeKeyChannels
        let closed = AsyncStream<Void>.makeStream()

        init(server: FakeKeyChannels) { self.server = server }

        func send(_ arguments: [KeyValueBytes], waits: Bool) async throws -> KeyValueReply {
            let (reply, isHeld) = try server.reply(to: arguments.map(\.quoted).joined(separator: " "))
            if isHeld {
                for await _ in closed.stream {}
                throw KeyValueConnectionError.lost
            }
            if let action = server.lock.withLock({ server.behindReply }) { await action() }
            return reply
        }

        func close() { closed.continuation.finish() }
    }
}

extension FakeKeyChannels {
    /// Through the gate the app uses, on a connection of its own.
    @MainActor
    func access(isProduction: Bool = false, prompter: (any WritePrompter)? = nil) -> KeyChannelAccess {
        access(on: GateTestSessions.keyValue(GateTestKeyValueConnection(), isProduction: isProduction), prompter: prompter)
    }

    @MainActor
    func access(on session: KeyValueSession, prompter: (any WritePrompter)?) -> KeyChannelAccess {
        KeyChannelAccess(
            open: { [self] database, _ in try open(database) },
            authorize: { await KeyValueWriteGate.authorize($0, on: session, presenter: prompter) },
            send: { try await KeyValueWriteGate.send($0, through: $1, of: session, authorization: $2) },
            line: { session.live.line }
        )
    }
}

extension GateTestSessions {
    /// One that opens again after `live.suspend()`, as after a drop of its
    /// SSH connection.
    static func reopenableKeyValue() -> KeyValueSession {
        KeyValueSession(
            profileID: nil, connection: GateTestKeyValueConnection(),
            capabilities: KeyValueCapabilities(write: true, ttl: true), driverDisplayName: "Redis",
            displayName: connectionName, connect: { GateTestKeyValueConnection() })
    }
}

@MainActor
@Suite("Key-value console", .serialized, .oneKeyboard)
struct KeyConsoleTests {
    private let server = FakeKeyChannels()

    private func makeConsole(isProduction: Bool = false, _ prompter: GateTestPrompter = GateTestPrompter(.decline)) -> KeyConsoleModel {
        KeyConsoleModel(database: 0, access: server.access(isProduction: isProduction, prompter: prompter))
    }

    private func run(_ text: String, in console: KeyConsoleModel) async {
        console.input = text
        console.run()
        await console.waitUntilDone()
    }

    @Test func aReplyFollowsItsCommand() async {
        let console = makeConsole()
        server.answer("GET k", .bytes("a b"))
        await run("GET k", in: console)
        #expect(console.entries.map(\.command) == ["GET k"])
        #expect(console.entries.first?.lines.map(\.text) == [#""a b""#])
        #expect(console.input.isEmpty)
        #expect(!console.isRunning)
        await run("PING", in: console)
        #expect(server.opened == [0], "one connection for all commands")
        let ids = console.entries.flatMap(\.lines).map(\.id)
        #expect(ids.count == 2 && Set(ids).count == 2, "each line is a row of its own")
    }

    @Test func pastedLinesStopAtTheFirstError() async {
        let console = makeConsole()
        server.answer("INCR k", .error("ERR value is not an integer"))
        await run("SET k v\n\nINCR k\r\nGET k\nSET l 1", in: console)
        #expect(server.sent == ["SET k v", "INCR k"])
        #expect(console.entries.count == 3)
        #expect(console.entries[1].outcome == .failed("ERR value is not an integer"))
        #expect(console.entries[2].outcome == .notRun(["GET k", "SET l 1"]))
    }

    /// The others of the transaction were carried out all the same.
    @Test func aCommandRefusedInATransactionStopsTheLinesBehindIt() async {
        let console = makeConsole(GateTestPrompter(.approve))
        for line in ["INCR k", "CONFIG SET requirepass s3cret", "INCR l"] { server.answer(line, .status("QUEUED")) }
        server.answer("EXEC", .list([.integer(1), .error("ERR s3cret is short"), .error("ERR value is not an integer")]))
        await run("MULTI\nINCR k\nCONFIG SET requirepass s3cret\nINCR l\nEXEC\nGET k", in: console)
        #expect(server.sent.last == "EXEC")
        #expect(console.entries.last?.outcome == .notRun(["GET k"]))
        let answer = console.entries.dropLast().last
        #expect(answer?.outcome == .reply)
        #expect(answer?.refusedCommands == 2)
        #expect(answer?.lines.map(\.text) == ["(integer) 1", "(error) ERR •••••• is short", "(error) ERR value is not an integer"])
        #expect(answer?.reply.items.count == 3)
        #expect(answer.map { KeyReplyLine.text(of: $0.reply).contains("s3cret") } == false)
    }

    /// The lines behind it were written for what the transaction does.
    @Test func aTransactionThatWasNotCarriedOutStopsTheLinesBehindIt() async {
        let console = makeConsole(GateTestPrompter(.approve))
        server.answer("INCR k", .status("QUEUED"))
        server.answer("EXEC", .null)
        await run("WATCH k\nMULTI\nINCR k\nEXEC\nDEL lock", in: console)
        #expect(server.sent.last == "EXEC")
        #expect(console.entries.last?.outcome == .notRun(["DEL lock"]))
        let reason = L("A watched key was changed meanwhile, so the server carried out nothing of the transaction.")
        #expect(console.entries.dropLast().last?.outcome == .failed(reason))
        #expect(console.state.prompt == "DB 0>")
    }

    @Test(arguments: ["GET k\nSET k \"v", "GET k\nSUBSCRIBE c", "HELLO 3 AUTH ann s3cret", "RESET", "QUIT"])
    func aLineThatCannotRunStopsAllOfThem(_ text: String) async {
        let console = makeConsole()
        await run(text, in: console)
        #expect(console.problem?.contains("s3cret") == false)
        #expect(console.input == text)
        #expect(server.sent.isEmpty)
        #expect(console.entries.isEmpty)
        #expect(console.history.isEmpty)
    }

    // MARK: Protection

    @Test func aWriteOnProductionAsks() async {
        let declined = GateTestPrompter(.decline)
        let console = makeConsole(isProduction: true, declined)
        await run("GET k", in: console)
        #expect(declined.prompts.isEmpty)
        for line in ["SET k v", "FROB k"] {
            await run(line, in: console)
            #expect(console.input == line)
            #expect(console.problem != nil)
        }
        #expect(declined.levels == [.confirm(.writeOnProduction), .confirm(.unrecognizedOnProduction)])
        #expect(server.sent == ["GET k"])
    }

    @Test(arguments: [true, false])
    func emptyingADatabaseIsTypedEverywhere(_ isProduction: Bool) async {
        let wrong = GateTestPrompter(.type("other"))
        let console = makeConsole(isProduction: isProduction, wrong)
        for line in ["FLUSHDB", "FLUSHALL"] { await run(line, in: console) }
        let name = GateTestSessions.connectionName
        #expect(wrong.levels == [.typedConfirm(objectName: name, reason: .emptyDatabase), .typedConfirm(objectName: name, reason: .emptyServer)])
        // "DB 0> FLUSHALL" would read as if it emptied that one alone.
        #expect(wrong.prompts.flatMap(\.operations).map(\.display) == ["DB 0> FLUSHDB", "FLUSHALL"])
        #expect(server.sent.isEmpty)
        await run("FLUSHDB", in: makeConsole(isProduction: isProduction, GateTestPrompter(.approve)))
        #expect(server.sent == ["FLUSHDB"])
    }

    /// Off production too, where a write to one key asks nothing.
    @Test func swappingTwoDatabasesAsks() async {
        let declined = GateTestPrompter(.decline)
        let console = makeConsole(declined)
        await run("SET k v", in: console)
        await run("SWAPDB 0 1", in: console)
        #expect(declined.levels == [.confirm(.swapDatabases)])
        #expect(declined.prompts.first?.operations.map(\.display) == ["SWAPDB 0 1"])
        #expect(server.sent == ["SET k v"])
    }

    @Test func thePromptShowsNoPassword() async {
        let prompter = GateTestPrompter(.approve)
        let console = makeConsole(isProduction: true, prompter)
        server.answer("CONFIG SET requirepass s3cret", .error("ERR s3cret is short"))
        await run("CONFIG SET requirepass s3cret", in: console)
        await run("GET k", in: console)
        let shown = prompter.prompts.flatMap(\.operations).map(\.display) + console.entries.map { "\($0.command) \($0.outcome)" }
        #expect(!shown.joined().contains("s3cret"))
        #expect(shown.first == "DB 0> CONFIG SET requirepass ••••••")
        #expect(console.history == ["GET k"])
        #expect(server.sent.first == "CONFIG SET requirepass s3cret")
    }

    // MARK: The connection

    @Test func aCommandThatWaitsEndsWithStop() async throws {
        let console = makeConsole(GateTestPrompter(.approve))
        server.hold("BLPOP q 0")
        console.input = "SELECT 3\nBLPOP q 0\nGET k"
        console.run()
        try await until("the command is under way") { server.sent.last == "BLPOP q 0" }
        console.stop()
        await console.waitUntilDone()
        #expect(!console.isRunning)
        #expect(console.entries.last?.outcome == .notRun(["GET k"]))
        // The server can have taken an element off the list all the same.
        let stopped = L("Stopped. The next command opens a new connection.") + " " + L("Whether the command was carried out is not known.")
        #expect(console.entries.dropLast().last?.outcome == .failed(stopped))
        await run("PING", in: console)
        #expect(server.opened == [3, 3], "a new connection on the same database")
        #expect(server.sent.last == "PING")
    }

    /// The connection is closed all the same, and the next command would meet
    /// the closed one.
    @Test func stopBehindTheLastReplyOpensANewConnection() async {
        let console = makeConsole()
        server.runBehindReply { console.stop() }
        await run("MULTI", in: console)
        server.runBehindReply(nil)
        #expect(console.entries.last?.outcome == .reply)
        #expect(console.problem == L("Stopped. The next command opens a new connection."))
        #expect(console.state.prompt == "DB 0>", "the server ended the transaction with the connection")
        await run("PING", in: console)
        #expect(server.opened == [0, 0])
        #expect(console.entries.last?.outcome == .reply)
    }

    @Test func aLostConnectionIsSaidAndNothingRepeated() async {
        let console = makeConsole()
        await run("MULTI", in: console)
        #expect(console.isInTransaction)
        server.fail("INCR k", KeyValueConnectionError.lost)
        await run("INCR k", in: console)
        guard case .failed(let message)? = console.entries.last?.outcome else {
            Issue.record("the loss is not shown"); return
        }
        #expect(message.hasPrefix(L("Connection lost")))
        #expect(!console.isInTransaction)
        #expect(server.sent == ["MULTI", "INCR k"])
        await run("PING", in: console)
        #expect(server.opened == [0, 0])
    }

    @Test func theDatabaseIsTheOneTheServerChose() async {
        let console = makeConsole()
        await run("SELECT 2", in: console)
        #expect(console.database == 2)
        server.answer("SELECT 99", .error("ERR DB index is out of range"))
        await run("SELECT 99", in: console)
        #expect(console.database == 2)
        server.answer("SELECT 5", .status("QUEUED"))
        await run("MULTI\nSELECT 5", in: console)
        #expect(console.state.prompt == "DB 2→5 MULTI>")
        await run("DISCARD", in: console)
        #expect(console.state.prompt == "DB 2>")
        server.answer("EXEC", .list([.status("OK")]))
        await run("MULTI\nSELECT 5\nEXEC", in: console)
        #expect(console.state.prompt == "DB 5>")
    }

    /// The server gives up a transaction when a line of it was refused, and
    /// what is typed next runs at once.
    @Test func aRefusedTransactionIsOver() async {
        let console = makeConsole()
        server.answer("SET a", .error("ERR wrong number of arguments for 'set' command"))
        server.answer("EXEC", .error("EXECABORT Transaction discarded because of previous errors."))
        for line in ["MULTI", "SET a", "EXEC"] { await run(line, in: console) }
        #expect(!console.isInTransaction)
        await run("SELECT 3", in: console)
        #expect(console.state.prompt == "DB 3>")
        server.answer("KEYS *", .list([.bytes("k")]))
        await run("KEYS *", in: console)
        #expect(console.entries.last?.prompt == "DB 3>")
        #expect(console.entries.last?.database == 3, "its names are not links to the keys of another database")
    }

    /// The question named the database that a queued SELECT was to choose.
    @Test func whatWasApprovedForOneDatabaseDoesNotRunOnAnother() async {
        let prompter = GateTestPrompter(.approve)
        let console = makeConsole(prompter)
        server.answer("SELECT 5", .status("QUEUED"))
        server.answer("EXEC", .null)
        await run("MULTI\nSELECT 5\nEXEC\nFLUSHDB", in: console)
        #expect(prompter.prompts.first?.operations.map(\.display).last == "DB 5> FLUSHDB")
        #expect(!server.sent.contains("FLUSHDB"))
        #expect(console.state.prompt == "DB 0>")
        await run("FLUSHDB", in: console)
        #expect(prompter.prompts.last?.operations.map(\.display) == ["DB 0> FLUSHDB"])
        #expect(server.sent.last == "FLUSHDB")
        let sent = server.sent
        await run("MULTI\nSELECT 5\nFLUSHDB\nEXEC", in: console)
        #expect(console.problem != nil)
        #expect(server.sent == sent, "not even MULTI was sent")
    }

    /// After an answer that does not say where the connection is.
    @Test func whatWasApprovedDoesNotRunWhereTheDatabaseIsNotKnown() async {
        let console = makeConsole(GateTestPrompter(.approve))
        server.answer("SELECT 3", .status("SOON"))
        await run("SELECT 3\nFLUSHDB", in: console)
        #expect(server.sent == ["SELECT 3"])
        #expect(console.state.prompt == "DB ?>")
        #expect(console.entries.last?.outcome == .failed(
            L("Not run: the line was meant for \("DB 3>") and the console is at \("DB ?>").")
        ))
    }

    /// No answer of the server was needed to know it.
    @Test(arguments: ["abc", "-1", "1.5"])
    func selectOfNoNumberIsSaidBeforeAnythingRuns(_ name: String) async {
        let console = makeConsole()
        await run("GET k\nSELECT \(name)\nSET k v", in: console)
        #expect(console.problem == L("SELECT takes the number of a database, and “\(name)” is none. Nothing was run."))
        #expect(server.sent.isEmpty)
    }

    /// The server can close the connection while nobody types.
    @Test func afterALostConnectionTheNextOneIsOnTheNamedDatabase() async {
        let prompter = GateTestPrompter(.approve)
        let console = makeConsole(prompter)
        await run("SELECT 3", in: console)
        server.fail("FLUSHDB", KeyValueConnectionError.lost)
        await run("FLUSHDB", in: console)
        #expect(server.sent == ["SELECT 3", "FLUSHDB"], "it is not repeated")
        let unknown = L("Whether the command was carried out is not known.")
        #expect(console.entries.last?.outcome == .failed(L("Connection lost") + ". " + unknown))
        server.fail("GET k", KeyValueConnectionError.lost)
        await run("GET k", in: console)
        #expect(console.entries.last?.outcome == .failed(L("Connection lost")), "a read leaves nothing behind")
        #expect(console.state.prompt == "DB 3>")
        server.answer("FLUSHDB", .status("OK"))
        server.keepDatabases(1)
        await run("FLUSHDB", in: console)
        #expect(server.sent.count == 3, "nothing runs where the number was refused")
        guard case .failed(let refusal)? = console.entries.last?.outcome else {
            Issue.record("the refusal is not shown"); return
        }
        #expect(refusal.hasPrefix("ERR DB index is out of range. "))
        #expect(refusal.contains("SELECT 0"))
        server.keepDatabases(16)
        await run("FLUSHDB", in: console)
        #expect(server.opened == [3, 3, 3])
        #expect(server.sent.last == "FLUSHDB")
        #expect(prompter.prompts.flatMap(\.operations).map(\.display) == Array(repeating: "DB 3> FLUSHDB", count: 3))
    }

    /// Every command would open the connection on the database that is gone,
    /// the SELECT that leaves it too.
    @Test func selectLeavesADatabaseThatIsGone() async {
        let console = makeConsole()
        await run("SELECT 3", in: console)
        server.keepDatabases(2)
        server.fail("GET k", KeyValueConnectionError.lost)
        await run("GET k", in: console)
        for line in ["GET k", "SELECT 7"] {
            await run(line, in: console)
            #expect(server.opened == [3], "\(line)")
            #expect(console.state.prompt == "DB 3>", "\(line)")
        }
        await run("SELECT 1\nSET k v", in: console)
        #expect(server.opened == [3, 1])
        #expect(server.sent.suffix(2) == ["SELECT 1", "SET k v"])
        #expect(console.state.prompt == "DB 1>")
    }

    /// The connection is opened on the number that SELECT asks for, so it is
    /// there also when that SELECT itself is refused.
    @Test func aRefusedSelectOnANewConnectionLeavesThePromptRight() async {
        let console = makeConsole()
        server.answer("SELECT 1", .error("BUSY the server is running a script"))
        await run("SELECT 1", in: console)
        #expect(server.opened == [1])
        #expect(console.state.prompt == "DB 1>")
    }

    @Test func nothingIsWrittenWhileTheStateIsNotKnown() async {
        let console = makeConsole(GateTestPrompter(.approve))
        server.answer("SET k v", .status("QUEUED"))
        server.answer("GET k", .status("QUEUED"))
        server.answer("EXEC", .error("NOPERM this user has no permissions to run the 'exec' command or its subcommand"))
        await run("MULTI\nSET k v\nEXEC", in: console)
        #expect(console.state.prompt == "DB 0 MULTI?>")
        let sent = server.sent
        for line in ["SET k v", "FROB", "EXEC", "GET k\nDEL k"] {
            await run(line, in: console)
            #expect(console.problem == console.state.unknown)
            #expect(console.input == line)
        }
        #expect(server.sent == sent)
        await run("GET k", in: console)
        #expect(server.sent.last == "GET k")
        await run("DISCARD\nSELECT 0\nDEL k", in: console)
        #expect(server.sent.last == "DEL k")
        #expect(console.state.prompt == "DB 0>")
    }

    /// The next connection is signed in as the settings say, which can be
    /// with more rights.
    @Test func aLostSignInIsSaid() async {
        let console = makeConsole()
        await run("AUTH ann s3cret\nSELECT 2", in: console)
        server.fail("GET k", KeyValueConnectionError.lost)
        await run("GET k", in: console)
        guard case .failed(let message)? = console.entries.last?.outcome else {
            Issue.record("the loss is not shown"); return
        }
        #expect(message.contains("ann"))
        await run("PING", in: console)
        #expect(server.opened == [0, 2])
        #expect(console.state == KeyConsoleState(database: 2))
    }

    /// The connection of the console goes with the SSH connection too, and a
    /// command behind the drop needs no second try.
    @Test func theConsoleGoesOnAfterALostSSHConnection() async throws {
        let session = GateTestSessions.reopenableKeyValue()
        let prompter = GateTestPrompter(.decline)
        let console = KeyConsoleModel(database: 0, access: server.access(on: session, prompter: prompter))
        await run("SELECT 2", in: console)
        session.live.suspend()
        await run("FLUSHDB", in: console)
        #expect(console.problem == DriverError.notSent(.connectionDown).localizedDescription)
        #expect(console.input == "FLUSHDB")
        #expect(prompter.prompts.isEmpty, "nothing asks about what cannot be sent")
        try await session.reopen()
        await run("GET k", in: console)
        #expect(console.entries.last?.outcome == .reply)
        #expect(console.problem == nil)
        #expect(server.sent == ["SELECT 2", "GET k"])
        #expect(server.opened == [2, 2])
    }

    /// EXEC would answer for a transaction that is gone, and without WATCH it
    /// overwrites what another client changed.
    @Test(arguments: ["MULTI", "WATCH k", "AUTH ann s3cret"])
    func whatTheLostConnectionHadIsNotAssumed(first: String) async throws {
        let session = GateTestSessions.reopenableKeyValue()
        let console = KeyConsoleModel(
            database: 0, access: server.access(on: session, prompter: GateTestPrompter(.approve)))
        await run(first, in: console)
        session.live.suspend()
        try await session.reopen()
        await run("GET k", in: console)
        #expect(server.sent.count == 1)
        #expect(console.problem?.contains("SSH") == true)
        #expect(console.state == KeyConsoleState(database: 0))
        #expect(console.input == "GET k")
        await run("GET k", in: console)
        #expect(server.sent.last == "GET k")
        #expect(server.opened == [0, 0])
    }

    /// The command can meet the drop before the console knows of it. MULTI and
    /// EXEC typed next would run without the watch.
    @Test func aWatchLostWithACommandIsSaid() async throws {
        let console = makeConsole()
        await run("WATCH k", in: console)
        server.fail("GET k", KeyValueConnectionError.lost)
        await run("GET k", in: console)
        guard case .failed(let message)? = console.entries.last?.outcome else {
            Issue.record("the loss is not shown"); return
        }
        #expect(message.contains("WATCH"))

        server.runBehindReply { console.stop() }
        await run("WATCH k", in: console)
        server.runBehindReply(nil)
        #expect(console.problem?.contains("WATCH") == true, "Stop ends the watch too")
    }

    /// Nothing is said of a watch that is over, nor after a command that only
    /// reads.
    @Test(arguments: ["WATCH k\nUNWATCH", "WATCH k\nMULTI\nDISCARD", "CLIENT LIST"])
    func whatIsOverIsNotMissed(first: String) async throws {
        let session = GateTestSessions.reopenableKeyValue()
        let console = KeyConsoleModel(
            database: 0, access: server.access(on: session, prompter: GateTestPrompter(.approve)))
        await run(first, in: console)
        session.live.suspend()
        try await session.reopen()
        await run("GET k", in: console)
        #expect(console.problem == nil)
        #expect(server.sent.last == "GET k")
        #expect(console.entries.last?.outcome == .reply)
    }

    /// The connection can go after the server has run the commands.
    @Test func aLostExecIsNotSaidToHaveDoneNothing() async {
        let console = makeConsole()
        server.fail("EXEC", KeyValueConnectionError.lost)
        await run("MULTI\nEXEC", in: console)
        let expected = L("Connection lost") + ". " + L("Whether the transaction was carried out is not known.")
        #expect(console.entries.last?.outcome == .failed(expected))
    }

    // MARK: Typing

    @Test func theArrowsRecallEarlierLines() async {
        let console = makeConsole()
        await run("GET a\nGET \"b c\"\nGET \"b c\"", in: console)
        console.input = "dra"
        #expect(!console.recall(1))
        #expect(console.recall(-1))
        #expect(console.input == #"GET "b c""#)
        #expect(console.recall(-1))
        #expect(console.input == "GET a")
        #expect(console.recall(-1))
        #expect(console.input == "GET a")
        #expect(console.recall(1))
        #expect(console.recall(1))
        #expect(console.input == "dra")
        console.input = "one\ntwo"
        #expect(!console.recall(-1), "the arrow moves in the text")
    }

    @Test func aNameIsCompleted() throws {
        let console = makeConsole()
        console.input = "GET k\nclient l"
        let first = try #require(console.suggestions.first)
        #expect(first.name == "CLIENT LIST")
        console.complete(first)
        #expect(console.input == "GET k\nCLIENT LIST ")
        #expect(console.hint?.name == "CLIENT LIST")
        console.input = "zadd scores "
        #expect(console.suggestions.isEmpty)
        #expect(console.hint?.syntax.hasSuffix("score member [score member …]") == true)
    }

    /// The keys reach the field, and it leaves quotes as they are typed.
    @Test func theFieldTakesArrowsAndTab() async throws {
        let console = makeConsole()
        await run("GET a", in: console)
        let host = NSHostingView(rootView: KeyConsoleView(model: console, listDatabase: 0, onOpenKey: { _ in }))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        @MainActor func editor(in view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, text.isEditable { return text }
            if let field = view as? NSTextField, field.isEditable {
                window.makeFirstResponder(field)
                return field.currentEditor() as? NSTextView
            }
            for child in view.subviews { if let found = editor(in: child) { return found } }
            return nil
        }
        let text = try #require(editor(in: host))
        #expect(!text.isAutomaticQuoteSubstitutionEnabled)
        #expect(!text.isAutomaticDashSubstitutionEnabled)
        window.makeFirstResponder(text)
        @MainActor func press(_ character: Int, code: UInt16) throws {
            let characters = String(UnicodeScalar(character)!)
            window.sendEvent(try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
            )))
        }
        try press(NSUpArrowFunctionKey, code: 126)
        try await until("the earlier line is back") { console.input == "GET a" }
        console.input = "zca"
        try press(9, code: 48)
        try await until("the name is completed") { console.input == "ZCARD " }
    }

    // MARK: Replies

    @Test func aReplyKeepsItsShape() {
        let reply = KeyValueReply.list([
            .bytes("a"), .list([.integer(1), .list([])]), .null, .bytes(""), .error("ERR x"),
            .map([.init(key: .bytes("k"), value: .list([.bytes(KeyValueBytes(Data([0xFF])))])), .init(key: .bytes("e"), value: .status("OK"))]),
        ])
        let lines = KeyReplyLine.lines(of: reply, limit: 100).lines
        #expect(lines.map { String(repeating: "  ", count: $0.level) + $0.label + "|" + $0.text } == [
            #"1)|"a""#,
            "2)|",
            "  1)|(integer) 1",
            "  2)|(empty list)",
            "3)|(nil)",
            #"4)|"""#,
            "5)|(error) ERR x",
            "6)|",
            #"  "k" =>|"#,
            #"    1)|"\xff""#,
            #"  "e" =>|OK"#,
        ])
        #expect(lines[4].kind == .missing)
        #expect(lines[6].kind == .error)
    }

    @Test func aLongReplyShowsItsStart() async {
        let console = makeConsole()
        server.answer("LRANGE l 0 -1", .list((0..<100_000).map { .integer($0) }))
        await run("LRANGE l 0 -1", in: console)
        #expect(console.entries[0].lines.count == KeyConsoleModel.linesAtFirst)
        #expect(console.entries[0].lineCount == 100_000)
        console.showMore(of: console.entries[0].id)
        #expect(console.entries[0].lines.count == KeyConsoleModel.linesAtFirst * 5)
    }

    /// The cursor of SCAN is no key, and neither is what GET answers.
    @Test func onlyTheNamesInAReplyAreKeys() async {
        let console = makeConsole()
        let names = KeyValueReply.list([.bytes("a"), .bytes("b")])
        server.answer("SCAN 0", .list([.bytes("17"), names]))
        server.answer("KEYS *", names)
        server.answer("RANDOMKEY", .bytes("c"))
        server.answer("GET k", .bytes("v"))
        await run("SCAN 0\nKEYS *\nRANDOMKEY\nGET k", in: console)
        let keys = console.entries.map { entry in entry.lines.compactMap { entry.key(in: $0) } }
        #expect(keys == [["a", "b"], ["a", "b"], ["c"], []])
    }

    @Test func largeRepliesAreNotAllKept() async {
        let console = KeyConsoleModel(database: 0, access: server.access(), keptBytes: 3000)
        server.answer("GET k", .bytes(KeyValueBytes(String(repeating: "x", count: 1000))))
        for _ in 0..<4 { await run("GET k", in: console) }
        #expect(console.entries.count == 2)
        #expect(console.entries.last?.lineCount == 1)
        server.answer("GET l", .bytes(KeyValueBytes(String(repeating: "x", count: 5000))))
        await run("GET l", in: console)
        #expect(console.entries.map(\.command) == ["GET l"], "the last reply stays, however large it is")
        await run("PING", in: console)
        #expect(console.entries.map(\.command) == ["PING"])
    }

    @Test func whatHoldsUpTheServerIsSaid() {
        let console = makeConsole()
        for line in ["keys *", "GET k\n  KEYS user:*", "KEYS"] {
            console.input = line
            #expect(console.warning != nil, "\(line)")
        }
        for line in ["", "SCAN 0", "GET KEYS", "KEYSPACE"] {
            console.input = line
            #expect(console.warning == nil, "\(line)")
        }
    }

    @Test func aPageOfTextIsShownAsLines() {
        let reply = KeyValueReply.bytes("# Server\r\nredis_version:7\r\n")
        #expect(KeyReplyLine.lines(of: reply, limit: 10).lines.map(\.text) == ["# Server", "redis_version:7", ""])
    }

    private func until(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<30_000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("waited in vain until \(what)")
    }
}

/// The answers are those of the servers that `KeyConsoleState` names.
@Suite("Key-value console state")
struct KeyConsoleStateTests {
    private func command(_ line: String) -> KeyValueCommand {
        KeyValueCommand(line.split(separator: " ").map { KeyValueBytes(String($0)) })
    }

    /// A transaction on database 0 in which `lines` wait.
    private func waiting(_ lines: String...) -> KeyConsoleState {
        var state = KeyConsoleState(database: 0)
        state.follow(command("MULTI"), .status("OK"))
        for line in lines { state.follow(command(line), .status("QUEUED")) }
        return state
    }

    private static let endings: [(String, KeyValueReply)] = [
        ("EXEC", .error("EXECABORT Transaction discarded because of previous errors.")),
        ("EXEC", .error("EXECABORT Transaction discarded because of: NOPERM User ann has no permissions to run the 'exec' command")),
        ("EXEC", .error("ERR EXEC without MULTI")),
        ("EXEC", .null),
        ("DISCARD", .status("OK")),
        ("DISCARD", .error("ERR DISCARD without MULTI")),
    ]

    @Test(arguments: endings)
    func aTransactionThatEndsWithoutRunningChoosesNoDatabase(_ line: String, _ reply: KeyValueReply) {
        var state = waiting("SELECT 5")
        state.follow(command("SET a"), .error("ERR wrong number of arguments for 'set' command"))
        #expect(state.prompt == "DB 0→5 MULTI>")
        state.follow(command(line), reply)
        #expect(state == KeyConsoleState(database: 0))
        state.follow(command("SELECT 3"), .status("OK"))
        #expect(state == KeyConsoleState(database: 3))
    }

    @Test func aRefusedDiscardLeavesTheTransactionOpen() {
        var state = waiting("SELECT 5")
        state.follow(command("DISCARD"), .error("NOPERM User ann has no permissions to run the 'discard' command"))
        #expect(state == waiting("SELECT 5"))
    }

    /// Each command of a transaction has an answer of its own.
    @Test func aTransactionThatRanDidWhatItsAnswersSay() {
        let begun = waiting("SELECT 5", "AUTH ann x", "SELECT 99")
        let ok = KeyValueReply.status("OK"), refused = KeyValueReply.error("ERR DB index is out of range")
        var state = begun
        state.follow(command("EXEC"), .list([ok, ok, refused]))
        #expect(state.prompt == "DB 5>")
        #expect(state.user == "ann")
        state = begun
        state.follow(command("EXEC"), .list([refused, .error("WRONGPASS invalid username-password pair"), refused]))
        #expect(state == KeyConsoleState(database: 0))
        state = begun
        state.follow(command("EXEC"), .list([ok]))
        #expect(state.prompt == "DB ?>")
        #expect(state.unknown != nil)
        state.follow(command("SELECT 2"), ok)
        #expect(state == KeyConsoleState(database: 2))
    }

    @Test func anAnswerAtOnceMeansThatNoTransactionIsOpen() {
        var state = waiting()
        state.follow(command("GET k"), .bytes("v"))
        #expect(state == KeyConsoleState(database: 0))
        // What a SELECT that waited has done is not known then.
        state = waiting("SELECT 5")
        state.follow(command("GET k"), .bytes("v"))
        #expect(state.prompt == "DB ?>")
    }

    @Test func aTransactionThatWasNotSeenIsNotKnown() {
        var state = KeyConsoleState(database: 0)
        state.follow(command("GET k"), .status("QUEUED"))
        #expect(state.prompt == "DB 0 MULTI?>")
        state.follow(command("SELECT 3"), .status("QUEUED"))
        #expect(!state.isKnown)
        state.follow(command("SELECT 3"), .status("OK"))
        #expect(state == KeyConsoleState(database: 3))
    }

    @Test func eachLineIsPlannedForItsDatabase() throws {
        let commands = ["SELECT 3", "MULTI", "SELECT 5", "GET k", "EXEC", "FLUSHDB"].map { command($0) }
        let steps = try KeyConsoleState(database: 0).steps(for: commands)
        #expect(steps.map(\.prompt) == ["DB 0>", "DB 3>", "DB 3 MULTI>", "DB 3→5 MULTI>", "DB 3→5 MULTI>", "DB 5>"])
        #expect(steps.last?.operation.display == "DB 5> FLUSHDB")
    }

    /// The server refuses the number of a waiting SELECT only at EXEC and then
    /// runs what is behind it where the connection was.
    @Test(arguments: ["FLUSHDB", "DEL k", "FROB"])
    func nothingIsWrittenBehindASelectThatWaits(_ line: String) throws {
        let state = waiting("SET k v", "SELECT 99")
        #expect(state.obstacle(to: command(line)) != nil)
        #expect(throws: KeyConsoleModel.Refusal.self) { _ = try state.steps(for: [command(line)]) }
        for other in ["GET k", "SELECT 3", "DISCARD", "EXEC", "AUTH ann x", "WATCH k", "UNWATCH", "CLIENT SETNAME me"] {
            #expect(state.obstacle(to: command(other)) == nil, "\(other)")
        }
        #expect(waiting("SET k v").obstacle(to: command(line)) == nil)
    }
}
