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
    private var openFailure: (any Error)?

    var sent: [String] { lock.withLock { sentCommands } }
    var opened: [Int] { lock.withLock { openedDatabases } }

    func answer(_ command: String, _ reply: KeyValueReply) { lock.withLock { replies[command] = reply; failures[command] = nil } }
    func fail(_ command: String, _ error: any Error) { lock.withLock { failures[command] = error } }
    func hold(_ command: String) { lock.withLock { _ = held.insert(command) } }
    func failOpening(_ error: (any Error)?) { lock.withLock { openFailure = error } }

    func open(_ database: Int) throws -> any KeyValueChannel {
        try lock.withLock {
            if let openFailure { throw openFailure }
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
            return reply
        }

        func close() { closed.continuation.finish() }
    }
}

extension FakeKeyChannels {
    /// Through the gate the app uses, on a connection of its own.
    @MainActor
    func access(isProduction: Bool = false, prompter: (any WritePrompter)? = nil) -> KeyChannelAccess {
        let session = GateTestSessions.keyValue(GateTestKeyValueConnection(), isProduction: isProduction)
        return KeyChannelAccess(
            open: { [self] database, _ in try open(database) },
            authorize: { await KeyValueWriteGate.authorize($0, on: session, presenter: prompter) },
            send: { try await KeyValueWriteGate.send($0, through: $1, of: session, authorization: $2) }
        )
    }
}

@MainActor
@Suite("Key-value console", .serialized)
struct KeyConsoleTests {
    private let server = FakeKeyChannels()

    private func console(isProduction: Bool = false, _ prompter: GateTestPrompter = GateTestPrompter(.decline)) -> KeyConsoleModel {
        KeyConsoleModel(database: 0, access: server.access(isProduction: isProduction, prompter: prompter))
    }

    private func run(_ text: String, in console: KeyConsoleModel) async {
        console.input = text
        console.run()
        await console.waitUntilDone()
    }

    @Test func aReplyFollowsItsCommand() async {
        let console = console()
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
        let console = console()
        server.answer("INCR k", .error("ERR value is not an integer"))
        await run("SET k v\n\nINCR k\r\nGET k\nSET l 1", in: console)
        #expect(server.sent == ["SET k v", "INCR k"])
        #expect(console.entries.count == 3)
        #expect(console.entries[1].outcome == .failed("ERR value is not an integer"))
        #expect(console.entries[2].outcome == .notRun(["GET k", "SET l 1"]))
    }

    @Test(arguments: ["GET k\nSET k \"v", "GET k\nSUBSCRIBE c", "HELLO 3 AUTH ann s3cret"])
    func aLineThatCannotRunStopsAllOfThem(_ text: String) async {
        let console = console()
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
        let console = console(isProduction: true, declined)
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
        await run("FLUSHALL", in: console(isProduction: isProduction, wrong))
        #expect(wrong.levels == [.typedConfirm(objectName: GateTestSessions.connectionName, reason: .emptyDatabase)])
        #expect(server.sent.isEmpty)
        await run("FLUSHDB", in: console(isProduction: isProduction, GateTestPrompter(.approve)))
        #expect(server.sent == ["FLUSHDB"])
    }

    @Test func thePromptShowsNoPassword() async {
        let prompter = GateTestPrompter(.approve)
        let console = console(isProduction: true, prompter)
        server.answer("CONFIG SET requirepass s3cret", .error("ERR s3cret is short"))
        await run("CONFIG SET requirepass s3cret", in: console)
        await run("GET k", in: console)
        let shown = prompter.prompts.flatMap(\.operations).map(\.display) + console.entries.map { "\($0.command) \($0.outcome)" }
        #expect(!shown.joined().contains("s3cret"))
        #expect(shown.first == "CONFIG SET requirepass ••••••")
        #expect(console.history == ["GET k"])
        #expect(server.sent.first == "CONFIG SET requirepass s3cret")
    }

    // MARK: The connection

    @Test func aCommandThatWaitsEndsWithStop() async throws {
        let console = console(GateTestPrompter(.approve))
        server.hold("BLPOP q 0")
        console.input = "SELECT 3\nBLPOP q 0\nGET k"
        console.run()
        try await until("the command is under way") { server.sent.last == "BLPOP q 0" }
        console.stop()
        await console.waitUntilDone()
        #expect(!console.isRunning)
        #expect(console.entries.last?.outcome == .notRun(["GET k"]))
        await run("PING", in: console)
        #expect(server.opened == [0, 3], "a new connection on the same database")
        #expect(server.sent.last == "PING")
    }

    @Test func aLostConnectionIsSaidAndNothingRepeated() async {
        let console = console()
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
        let console = console()
        await run("SELECT 2", in: console)
        #expect(console.database == 2)
        server.answer("SELECT 99", .error("ERR DB index is out of range"))
        await run("SELECT 99", in: console)
        #expect(console.database == 2)
        server.answer("SELECT 5", .status("QUEUED"))
        await run("MULTI\nSELECT 5", in: console)
        #expect(console.database == 2)
        await run("DISCARD", in: console)
        #expect(console.database == 2)
        await run("MULTI\nSELECT 5\nEXEC", in: console)
        #expect(console.database == 5)
    }

    // MARK: Typing

    @Test func theArrowsRecallEarlierLines() async {
        let console = console()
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
        let console = console()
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
        let console = console()
        await run("GET a", in: console)
        let host = NSHostingView(rootView: KeyConsoleView(model: console, listDatabase: 0, onOpenKey: { _ in }))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        func editor(in view: NSView) -> NSTextView? {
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
        func press(_ character: Int, code: UInt16) throws {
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
        let console = console()
        server.answer("LRANGE l 0 -1", .list((0..<100_000).map { .integer($0) }))
        await run("LRANGE l 0 -1", in: console)
        #expect(console.entries[0].lines.count == KeyConsoleModel.linesAtFirst)
        #expect(console.entries[0].lineCount == 100_000)
        console.showMore(of: console.entries[0].id)
        #expect(console.entries[0].lines.count == KeyConsoleModel.linesAtFirst * 5)
    }

    @Test func aPageOfTextIsShownAsLines() {
        let reply = KeyValueReply.bytes("# Server\r\nredis_version:7\r\n")
        #expect(KeyReplyLine.lines(of: reply, limit: 10).lines.map(\.text) == ["# Server", "redis_version:7", ""])
    }

    private func until(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<2000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("waited in vain until \(what)")
    }
}
