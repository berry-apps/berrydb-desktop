import BerryCore
import BerryDriverKit
import BerryKeyValueKit
import Foundation
import Observation

/// What the console and the Server view do with the server. `send` runs only
/// what `authorize` approved.
@MainActor
struct KeyChannelAccess {
    var open: @MainActor (_ database: Int, _ timeLimit: Duration?) async throws -> any KeyValueChannel
    /// Nil when it was not approved.
    var authorize: @MainActor ([KeyCommandStep]) async -> WriteAuthorization?
    var send: @MainActor (KeyCommandStep, any KeyValueChannel, WriteAuthorization) async throws -> KeyValueReply
    /// `ReopenableConnection.line`: a channel opened while it was another
    /// number has ended with its SSH connection.
    var line: @MainActor () -> Int? = { 0 }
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
        /// Where the command ran, as the field showed it.
        let prompt: String
        /// The database that the names in the reply are from; nil where a
        /// transaction can have had more than one, or none is known.
        let database: Int?
        /// Without passwords.
        let command: String
        var outcome: Outcome
        /// The first part of the reply.
        var lines: [KeyReplyLine] = []
        var lineCount = 0
        /// How deep in the reply the names of keys stand; nil when it is not
        /// known to have any.
        var keyLevel: Int?
        var reply: KeyValueReply = .null
        /// About how much memory the reply takes.
        var size = 0
        /// How many commands of the transaction the server refused. The
        /// others were carried out all the same.
        var refusedCommands = 0

        /// The key that `line` names.
        func key(in line: KeyReplyLine) -> KeyValueBytes? { line.level == keyLevel ? line.bytes : nil }
    }

    static let keptEntries = 200
    /// The replies that are kept take about this much memory together, or the
    /// last one alone.
    static let keptBytes = 64 << 20
    static let linesAtFirst = 200
    static let recalled = 200

    var input = "" {
        didSet { if input != oldValue { problem = nil } }
    }
    /// Why the typed text was not run.
    private(set) var problem: String?
    private(set) var entries: [Entry] = []
    private(set) var isRunning = false
    private(set) var state: KeyConsoleState

    @ObservationIgnored private var channel: (any KeyValueChannel)?
    /// `KeyChannelAccess.line` when `channel` was opened.
    @ObservationIgnored private var line: Int?
    /// The commands that set something on the connection that `state` does
    /// not follow, which the next connection does not have.
    @ObservationIgnored private var settings: Set<String> = []
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var isStopping = false
    /// Lines without passwords, only in memory.
    @ObservationIgnored private(set) var history: [String] = []
    @ObservationIgnored private var recall: (index: Int, draft: String)?
    @ObservationIgnored private var ids = 0
    @ObservationIgnored private let access: KeyChannelAccess
    @ObservationIgnored private let keptBytes: Int

    init(database: Int, access: KeyChannelAccess, keptBytes: Int = KeyConsoleModel.keptBytes) {
        state = KeyConsoleState(database: database)
        self.access = access
        self.keptBytes = keptBytes
    }

    var database: Int { state.database }
    /// Between MULTI and EXEC.
    var isInTransaction: Bool { state.queued != nil }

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

    /// What a typed command does to others. KEYS is a read, so nothing asks
    /// before it, but the server answers nobody else until it is through:
    /// https://valkey.io/commands/keys/
    var warning: String? {
        let lines = input.split(whereSeparator: \.isNewline)
        let readsAll = lines.contains { $0.split(separator: " ", maxSplits: 1).first?.uppercased() == "KEYS" }
        guard readsAll else { return nil }
        return L("KEYS goes through all keys at once, and every other client waits until it is done. SCAN reads them in parts.")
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
            if isStopping, channel != nil {
                // Stop came behind the last reply and closed the connection.
                let sentences = [L("Stopped. The next command opens a new connection.")] + goneWithConnection
                forgetConnection()
                problem = sentences.joined(separator: " ")
            }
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
        guard let current = access.line() else {
            return problem = DriverError.notSent(.connectionDown).localizedDescription
        }
        if channel != nil, line != current {
            let hasLostState = !settings.isEmpty || state != KeyConsoleState(database: state.database)
            forgetConnection()
            // The lines were written for what the lost connection had.
            if hasLostState {
                return problem = L("The SSH connection dropped. A transaction that was open is gone, and so is what AUTH, WATCH or CLIENT had set. Nothing was run. Run it again to go on with a new connection.")
            }
        }
        let steps: [KeyCommandStep]
        do throws(Refusal) {
            steps = try state.steps(for: commands)
        } catch {
            return problem = error.message
        }
        guard let authorization = await access.authorize(steps) else {
            return problem = WriteNotApprovedError().localizedDescription
        }
        defer { authorization.finish() }
        if input == typed { input = "" }
        recall = nil
        remember(commands)
        for (index, step) in steps.enumerated() {
            guard await run(step, authorization) else {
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
    private func run(_ step: KeyCommandStep, _ authorization: WriteAuthorization) async -> Bool {
        let command = step.command
        let id = append(command.display, .running)
        // What was approved for one database is not run on another.
        guard step.prompt == state.prompt else {
            let message = L("Not run: the line was meant for \(step.prompt ?? "") and the console is at \(state.prompt).")
            set(id) { $0.outcome = .failed(message) }
            return false
        }
        var wasSent = false
        do {
            if isStopping { throw KeyValueConnectionError.lost }
            let channel: any KeyValueChannel
            guard let current = access.line(), self.channel == nil || line == current else {
                throw DriverError.notSent(.connectionDown)
            }
            if let open = self.channel {
                channel = open
            } else {
                // The number chosen before can be gone, as after a restart
                // with fewer databases, and a SELECT leaves it anyway.
                let database = command.selectedDatabase ?? state.database
                channel = try await open(database)
                self.channel = channel
                line = current
                // That is where it is, whatever becomes of the command.
                state = KeyConsoleState(database: database)
            }
            wasSent = true
            let answer = try await access.send(step, channel, authorization)
            let reply = state.shown(answer, to: command)
            state.follow(command, answer)
            if case .error(let message) = reply {
                set(id) { $0.outcome = .failed(command.withoutSecrets(message)) }
                return false
            }
            followSettings(of: command)
            if command.info?.name == "EXEC", reply == .null {
                set(id) { $0.outcome = .failed(L("A watched key was changed meanwhile, so the server carried out nothing of the transaction.")) }
                return false
            }
            let limit = Self.linesAtFirst
            // All of it is counted, and a reply can have a million elements.
            let start = await Task.detached { KeyReplyLine.Start(of: reply, id: id, limit: limit) }.value
            let refused = command.info?.name == "EXEC" ? reply.items.filter(\.isError).count : 0
            set(id) {
                $0.outcome = .reply
                $0.reply = reply
                $0.size = start.size
                ($0.lines, $0.lineCount) = (start.lines, start.count)
                $0.keyLevel = Self.keyLevel(in: command)
                $0.refusedCommands = refused
            }
            dropOldEntries()
            return refused == 0
        } catch let error as WriteNotApprovedError {
            // Nothing was sent, so the connection is as it was, and DISCARD
            // still ends its transaction.
            set(id) { $0.outcome = .failed(error.localizedDescription) }
            return false
        } catch {
            let (lost, gone) = (state, goneWithConnection)
            forgetConnection()
            var sentences = [isStopping ? L("Stopped. The next command opens a new connection.") : KeyValueWriteGate.message(for: error)]
            if lost.queued != nil || !lost.isTransactionKnown {
                sentences.append(command.info?.name == "EXEC"
                    ? L("Whether the transaction was carried out is not known.") : L("The open transaction was not run."))
            } else if wasSent, command.changesData {
                sentences.append(L("Whether the command was carried out is not known."))
            }
            sentences += gone
            let message = sentences.count == 1 ? sentences[0] : sentences.map(KeyValueWriteGate.sentence).joined(separator: " ")
            set(id) { $0.outcome = .failed(command.withoutSecrets(message)) }
            return false
        }
    }

    /// Says how to go on when the server does not take the number.
    private func open(_ database: Int) async throws -> any KeyValueChannel {
        do {
            return try await access.open(database, nil)
        } catch let refusal as KeyValueServerError where database != 0 {
            let reason = KeyValueWriteGate.sentence(refusal.message)
            throw KeyValueServerError(message: reason + " " + L("The console could not be opened on database \(database). SELECT with another number, such as SELECT 0, opens it there."))
        }
    }

    /// SCAN answers with its cursor and, one level below, the names.
    private static func keyLevel(in command: KeyValueCommand) -> Int? {
        switch command.info?.name {
        case "KEYS", "RANDOMKEY", "CLUSTER GETKEYSINSLOT": 0
        case "SCAN": 1
        default: nil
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

    /// EXEC, DISCARD and UNWATCH end what WATCH began:
    /// https://valkey.io/commands/watch/
    private func followSettings(of command: KeyValueCommand) {
        guard let name = command.info?.name else { return }
        switch name {
        case "WATCH", "READONLY", "CLIENT SETNAME", "CLIENT SETINFO", "CLIENT NO-EVICT", "CLIENT NO-TOUCH":
            settings.insert(name)
        case "EXEC", "DISCARD", "UNWATCH":
            settings.remove("WATCH")
        case "READWRITE":
            settings.remove("READONLY")
        default:
            break
        }
    }

    /// What the next connection does not have, apart from an open transaction.
    private var goneWithConnection: [String] {
        var sentences: [String] = []
        if let user = state.user {
            sentences.append(L("AUTH had signed in as \(user). The new connection is signed in as the settings of the connection say."))
        }
        if !settings.isEmpty {
            let names = settings.sorted().formatted(.list(type: .and))
            sentences.append(L("The new connection has nothing of what \(names) had set. Run that again if the next commands need it."))
        }
        return sentences
    }

    private func forgetConnection() {
        channel?.close()
        channel = nil
        settings = []
        // The next one is opened on this database, without a transaction.
        state = KeyConsoleState(database: state.database)
    }

    /// For the end of the session.
    func close() {
        stop()
        forgetConnection()
    }

    // MARK: Replies

    @discardableResult
    private func append(_ command: String, _ outcome: Entry.Outcome) -> Int {
        ids += 1
        let database = state.isKnown && !isInTransaction ? state.database : nil
        entries.append(Entry(id: ids, prompt: state.prompt, database: database, command: command, outcome: outcome))
        dropOldEntries()
        return ids
    }

    private func dropOldEntries() {
        var dropped = max(entries.count - Self.keptEntries, 0)
        var size = 0
        for entry in entries.dropFirst(dropped) { size += entry.size }
        while size > keptBytes, dropped < entries.count - 1 {
            size -= entries[dropped].size
            dropped += 1
        }
        if dropped > 0 { entries.removeFirst(dropped) }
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

    /// What a reply is shown with at first.
    struct Start: Sendable {
        let lines: [KeyReplyLine]
        let count: Int
        let size: Int

        init(of reply: KeyValueReply, id: Int, limit: Int) {
            let shown = KeyReplyLine.lines(of: reply, id: id, limit: limit)
            lines = shown.lines
            count = shown.count
            size = reply.size
        }
    }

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

extension KeyValueReply {
    var isError: Bool { if case .error = self { true } else { false } }

    /// About how many bytes of memory it takes. An element takes some however
    /// short its value is.
    var size: Int {
        let place = 64
        switch self {
        case .null, .integer, .double, .bool: return place
        case .status(let text), .error(let text): return place + text.utf8.count
        case .bytes(let bytes): return place + bytes.data.count
        case .list(let items), .set(let items): return items.reduce(place) { $0 + $1.size }
        case .map(let pairs): return pairs.reduce(place) { $0 + $1.key.size + $1.value.size }
        }
    }
}
