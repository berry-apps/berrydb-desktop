import BerryCore
import BerryKeyValueKit
import Foundation
import Observation

/// What the console and the Server view do with the server. `send` runs only
/// what `authorize` approved.
@MainActor
struct KeyChannelAccess {
    var open: @MainActor (_ database: Int, _ timeLimit: Duration?) async throws -> any KeyValueChannel
    /// Nil when it was not approved.
    var authorize: @MainActor ([KeyValueCommand]) async -> WriteAuthorization?
    var send: @MainActor (KeyValueCommand, any KeyValueChannel, WriteAuthorization) async throws -> KeyValueReply
}

/// Commands typed by hand, and their replies, on a connection of their own:
/// a database chosen here is not the one of the key list.
@MainActor
@Observable
final class KeyConsoleModel {
    struct Entry: Identifiable {
        enum Outcome: Equatable {
            case running
            case reply
            case failed(String)
            /// The lines behind one that failed.
            case notRun([String])
        }

        let id: Int
        let database: Int
        /// Without passwords.
        let command: String
        var outcome: Outcome
        /// The first part of the reply.
        var lines: [KeyReplyLine] = []
        var lineCount = 0
        /// The names in the reply are names of keys.
        var listsKeys = false
        var reply: KeyValueReply = .null
    }

    static let keptEntries = 200
    static let linesAtFirst = 200
    static let recalled = 200

    var input = "" {
        didSet { if input != oldValue { problem = nil } }
    }
    /// Why the typed text was not run.
    private(set) var problem: String?
    private(set) var entries: [Entry] = []
    private(set) var isRunning = false
    private(set) var database: Int
    /// Between MULTI and EXEC.
    private(set) var isInTransaction = false

    @ObservationIgnored private var channel: (any KeyValueChannel)?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var isStopping = false
    /// Chosen in an open transaction, which has not run yet.
    @ObservationIgnored private var queuedDatabase: Int?
    /// Lines without passwords, only in memory.
    @ObservationIgnored private(set) var history: [String] = []
    @ObservationIgnored private var recall: (index: Int, draft: String)?
    @ObservationIgnored private var ids = 0
    @ObservationIgnored private let access: KeyChannelAccess

    init(database: Int, access: KeyChannelAccess) {
        self.database = database
        self.access = access
    }

    // MARK: Typing

    private var lastLine: String { input.split(separator: "\n", omittingEmptySubsequences: false).last.map(String.init) ?? "" }

    /// The commands that start as the typed line does.
    var suggestions: [KeyValueCommandInfo] {
        let line = lastLine
        guard !line.isEmpty, line.first?.isWhitespace == false else { return [] }
        return Array(KeyValueCommandInfo.completions(of: line).filter { $0.name != line.uppercased() }.prefix(6))
    }

    /// The command being typed, for its arguments to be shown.
    var hint: KeyValueCommandInfo? {
        guard let arguments = try? KeyValueCommandLine.arguments(of: lastLine) else { return nil }
        return KeyValueCommandInfo.info(for: arguments)
    }

    func complete(_ command: KeyValueCommandInfo) {
        input = input.dropLast(lastLine.count) + command.name + " "
    }

    /// Puts an earlier line (-1) or a later one (1) into the field. False
    /// when the arrow has its usual meaning in the text.
    func recall(_ step: Int) -> Bool {
        guard !input.contains("\n") || recall != nil, !history.isEmpty else { return false }
        let index = (recall?.index ?? history.count) + step
        guard index >= 0, index <= history.count, recall != nil || step < 0 else { return recall != nil }
        let draft = recall?.draft ?? input
        input = index == history.count ? draft : history[index]
        recall = index == history.count ? nil : (index, draft)
        return true
    }

    // MARK: Running

    func run() {
        guard !isRunning else { return }
        let commands: [KeyValueCommand]
        do throws(Refusal) {
            commands = try Self.commands(in: input)
        } catch {
            return problem = error.message
        }
        guard !commands.isEmpty else { return }
        isRunning = true
        isStopping = false
        task = Task {
            await run(commands)
            isRunning = false
        }
    }

    func waitUntilDone() async { await task?.value }

    struct Refusal: Error, Equatable {
        let message: String
    }

    /// All lines are read before the first one runs, so a mistake in the last
    /// one does not leave half of the others done.
    static func commands(in text: String) throws(Refusal) -> [KeyValueCommand] {
        var commands: [KeyValueCommand] = []
        for (index, line) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let arguments: [KeyValueBytes]
            do throws(KeyValueCommandLine.Failure) {
                arguments = try KeyValueCommandLine.arguments(of: String(line))
            } catch .unclosedQuote {
                throw Refusal(message: L("Line \(index + 1): a quote is not closed. Nothing was run."))
            } catch {
                throw Refusal(message: L("Line \(index + 1): a space is missing behind a closing quote. Nothing was run."))
            }
            guard !arguments.isEmpty else { continue }
            let command = KeyValueCommand(arguments)
            if command.takesConnection, let name = command.info?.name {
                throw Refusal(message: L(
                    "\(name) takes over the connection, so that the reply to the next command could not be read. It does not run here. Nothing was run."
                ))
            }
            commands.append(command)
        }
        return commands
    }

    private func run(_ commands: [KeyValueCommand]) async {
        let typed = input
        guard let authorization = await access.authorize(commands) else {
            return problem = WriteNotApprovedError().localizedDescription
        }
        defer { authorization.finish() }
        if input == typed { input = "" }
        recall = nil
        remember(commands)
        for (index, command) in commands.enumerated() {
            guard await run(command, authorization) else {
                let left = commands.dropFirst(index + 1)
                if !left.isEmpty { append("", .notRun(left.map(\.display))) }
                return
            }
        }
    }

    private func remember(_ commands: [KeyValueCommand]) {
        for command in commands where !command.hasSecrets {
            let line = command.arguments.map(\.quoted).joined(separator: " ")
            if history.last != line, line.utf8.count < 10_000 { history.append(line) }
        }
        history.removeFirst(max(history.count - Self.recalled, 0))
    }

    /// False when the lines behind it must not run.
    private func run(_ command: KeyValueCommand, _ authorization: WriteAuthorization) async -> Bool {
        let id = append(command.display, .running)
        do {
            if isStopping { throw KeyValueConnectionError.lost }
            let channel: any KeyValueChannel
            if let open = self.channel {
                channel = open
            } else {
                channel = try await access.open(database, nil)
                self.channel = channel
            }
            let reply = try await access.send(command, channel, authorization)
            if case .error(let message) = reply {
                set(id) { $0.outcome = .failed(command.withoutSecrets(message)) }
                return false
            }
            follow(command, reply)
            let (lines, count) = KeyReplyLine.lines(of: reply, id: id, limit: Self.linesAtFirst)
            set(id) {
                $0.outcome = .reply
                $0.reply = reply
                ($0.lines, $0.lineCount) = (lines, count)
                $0.listsKeys = ["KEYS", "SCAN", "RANDOMKEY", "CLUSTER GETKEYSINSLOT"].contains(command.info?.name ?? "")
            }
            return true
        } catch {
            let wasInTransaction = isInTransaction
            forgetConnection()
            var message = isStopping ? L("Stopped. The next command opens a new connection.") : KeyValueWriteGate.message(for: error)
            if wasInTransaction { message += " " + L("The open transaction was not run.") }
            set(id) { $0.outcome = .failed(command.withoutSecrets(message)) }
            return false
        }
    }

    /// Ends the command under way by closing the connection it runs on; there
    /// is no other way to end one that waits.
    func stop() {
        guard isRunning else { return }
        isStopping = true
        task?.cancel()
        channel?.close()
    }

    private func forgetConnection() {
        channel?.close()
        (channel, isInTransaction, queuedDatabase) = (nil, false, nil)
    }

    /// For the end of the session.
    func close() {
        stop()
        forgetConnection()
    }

    /// What the command changed of the connection.
    private func follow(_ command: KeyValueCommand, _ reply: KeyValueReply) {
        switch command.info?.name {
        case "MULTI": isInTransaction = true
        case "DISCARD": (isInTransaction, queuedDatabase) = (false, nil)
        case "EXEC":
            // Nil when a watched key had changed and nothing was run.
            if reply != .null, let queuedDatabase { database = queuedDatabase }
            (isInTransaction, queuedDatabase) = (false, nil)
        case "SELECT":
            guard let number = command.arguments.last?.text.flatMap(Int.init) else { return }
            if isInTransaction { queuedDatabase = number } else { database = number }
        default: break
        }
    }

    // MARK: Replies

    @discardableResult
    private func append(_ command: String, _ outcome: Entry.Outcome) -> Int {
        ids += 1
        entries.append(Entry(id: ids, database: database, command: command, outcome: outcome))
        entries.removeFirst(max(entries.count - Self.keptEntries, 0))
        return ids
    }

    private func set(_ id: Int, _ change: (inout Entry) -> Void) {
        if let index = entries.lastIndex(where: { $0.id == id }) { change(&entries[index]) }
    }

    func showMore(of id: Int) {
        set(id) { $0.lines = KeyReplyLine.lines(of: $0.reply, id: id, limit: $0.lines.count * 5).lines }
    }

    func clear() {
        if !isRunning { entries = [] }
    }
}

/// One line of a reply, written as `redis-cli` does.
struct KeyReplyLine: Identifiable, Equatable {
    enum Kind { case value, missing, error }

    /// The lines of all replies are rows of one lazy list, which shows the
    /// wrong ones when two have the same ID.
    struct ID: Hashable {
        let reply: Int
        let place: Int
    }

    let id: ID
    let level: Int
    /// The place in a list, or the name in a map.
    let label: String
    let text: String
    var kind = Kind.value
    /// The value itself, which can be the name of a key.
    var bytes: KeyValueBytes?

    static let longestText = 2000

    /// The first `limit` lines and the number of all. Values are cut unless
    /// `isWhole`.
    static func lines(of reply: KeyValueReply, id: Int = 0, limit: Int, isWhole: Bool = false) -> (lines: [KeyReplyLine], count: Int) {
        var writer = Writer(id: id, limit: limit, longest: isWhole ? .max : longestText)
        // INFO and its like answer with a page of text.
        if case .bytes(let bytes) = reply, let text = bytes.text, text.contains(where: \.isNewline) {
            for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) { writer.add(0, "", String(line)) }
        } else {
            writer.add(reply, level: 0, label: "")
        }
        return (writer.lines, writer.count)
    }

    static func text(of reply: KeyValueReply) -> String {
        lines(of: reply, limit: .max, isWhole: true).lines
            .map { String(repeating: "   ", count: $0.level) + ($0.label.isEmpty ? "" : $0.label + " ") + $0.text }
            .joined(separator: "\n")
    }

    private struct Writer {
        let id: Int
        let limit: Int
        let longest: Int
        var lines: [KeyReplyLine] = []
        var count = 0

        mutating func add(
            _ level: Int, _ label: String, _ text: @autoclosure () -> String, _ kind: Kind = .value, _ bytes: KeyValueBytes? = nil
        ) {
            if count < limit { lines.append(KeyReplyLine(id: ID(reply: id, place: count), level: level, label: label, text: text(), kind: kind, bytes: bytes)) }
            count += 1
        }

        mutating func add(_ reply: KeyValueReply, level: Int, label: String) {
            let longest = longest
            switch reply {
            case .null: add(level, label, "(nil)", .missing)
            case .status(let text): add(level, label, text)
            case .error(let text): add(level, label, "(error) " + text, .error)
            case .integer(let number): add(level, label, "(integer) \(number)")
            case .double(let number): add(level, label, "(double) \(number)")
            case .bool(let flag): add(level, label, flag ? "(true)" : "(false)")
            case .bytes(let bytes): add(level, label, bytes.inQuotes(upTo: longest), .value, bytes)
            case .list(let items): add(items, "(empty list)", level, label, mark: ")")
            case .set(let items): add(items, "(empty set)", level, label, mark: "~")
            case .map(let pairs):
                guard !pairs.isEmpty else { return add(level, label, "(empty map)", .missing) }
                if !label.isEmpty { add(level, label, "") }
                for pair in pairs {
                    let name = pair.key.bytes?.inQuotes(upTo: longest) ?? "?"
                    add(pair.value, level: label.isEmpty ? level : level + 1, label: name + " =>")
                }
            }
        }

        private mutating func add(
            _ items: [KeyValueReply], _ empty: String, _ level: Int, _ label: String, mark: String
        ) {
            guard !items.isEmpty else { return add(level, label, empty, .missing) }
            if !label.isEmpty { add(level, label, "") }
            for (place, item) in items.enumerated() {
                add(item, level: label.isEmpty ? level : level + 1, label: "\(place + 1)\(mark)")
            }
        }
    }
}
