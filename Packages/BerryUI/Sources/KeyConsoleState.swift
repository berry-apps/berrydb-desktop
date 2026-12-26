import BerryCore
import BerryDriverKit
import BerryKeyValueKit

/// Where the connection of the console stands: the chosen database, the open
/// transaction and the sign-in. It follows from the answers of the server
/// alone, and where an answer leaves it open it says so.
///
/// What the server does was read, not tried, in `multi.c`, `db.c` and
/// `server.c` of Redis 6.0.0 and Valkey 7.2.4 and 9.0.0.
struct KeyConsoleState: Equatable {
    /// The one chosen last, as far as the answers said.
    private(set) var database: Int
    private(set) var isDatabaseKnown = true
    /// The commands that wait for EXEC, in their order; nil outside a
    /// transaction.
    private(set) var queued: [KeyValueCommand]?
    /// Whether a transaction is open, and what waits in it.
    private(set) var isTransactionKnown = true
    /// Whose AUTH the server accepted on this connection.
    private(set) var user: String?

    init(database: Int) { self.database = database }

    var isKnown: Bool { isDatabaseKnown && isTransactionKnown }

    /// The database a waiting SELECT will choose for the commands behind it,
    /// unless the server refuses the number. It does that at EXEC and then
    /// runs those commands on the database chosen before.
    private var queuedDatabase: String? {
        queued?.last { $0.info?.name == "SELECT" }?.arguments.last?.display
    }

    /// Stands in front of a line, and in front of a command in the question
    /// before it runs.
    var prompt: String {
        var text = "DB " + (isDatabaseKnown ? String(database) : "?")
        if let queuedDatabase { text += "→" + queuedDatabase }
        if !isTransactionKnown { text += " MULTI?" } else if queued != nil { text += " MULTI" }
        return text + ">"
    }

    // MARK: Not known

    /// What to do where an answer left the state open; nil when it is known.
    var unknown: String? {
        if !isTransactionKnown {
            return L("The server's answer does not say whether a transaction is still open. DISCARD ends one. Until then only commands that read run here.")
        }
        guard !isDatabaseKnown else { return nil }
        return L("The server's answer does not say which database is chosen. SELECT with a number chooses one. Until then only commands that read run here.")
    }

    /// Why `command` has to wait until it is known where it would run; nil
    /// when it does not. A read harms no database.
    func obstacle(to command: KeyValueCommand) -> String? {
        let name = command.info?.name ?? ""
        guard name != "SELECT", name != "DISCARD", command.operation.effect != .read else { return nil }
        if let unknown { return unknown }
        // AUTH, WATCH and their like do the same on every database.
        guard queuedDatabase != nil, command.changesData else { return nil }
        return L("SELECT waits for EXEC, and only then the server says whether it takes the number. If it does not, the commands behind it run on database \(database). Choose the database before MULTI.")
    }

    // MARK: Following

    /// Takes over what `reply` says about the connection `command` ran on.
    mutating func follow(_ command: KeyValueCommand, _ reply: KeyValueReply) {
        if case .error(let message) = reply { return followRefusal(of: command, message) }
        switch command.info?.name {
        case "MULTI":
            (queued, isTransactionKnown) = ([], true)
        case "DISCARD":
            endTransaction()
        case "EXEC":
            followTransaction(reply)
        default:
            guard reply != .status("QUEUED") else {
                // Without a MULTI that was seen, what else waits is not known.
                if queued == nil { isTransactionKnown = false } else { queued?.append(command) }
                return
            }
            // In a transaction every other command is queued, so none is open.
            // One that was believed open ended unseen, and whether its SELECT
            // ran is not known.
            if queuedDatabase != nil { isDatabaseKnown = false }
            endTransaction()
            apply(command, reply)
        }
    }

    /// `reply` as it can be shown. In the answers to the commands of a
    /// transaction an error can repeat a password of one of them.
    func shown(_ reply: KeyValueReply, to command: KeyValueCommand) -> KeyValueReply {
        guard command.info?.name == "EXEC", case .list(let replies) = reply else { return reply }
        let secret = (queued ?? []).filter(\.hasSecrets)
        guard !secret.isEmpty else { return reply }
        return .list(replies.map { (answer: KeyValueReply) -> KeyValueReply in
            guard case .error(let message) = answer else { return answer }
            var text = message
            for command in secret { text = command.withoutSecrets(text) }
            return .error(text)
        })
    }

    private mutating func endTransaction() { (queued, isTransactionKnown) = (nil, true) }

    /// What a command did that ran, by itself or in a transaction.
    private mutating func apply(_ command: KeyValueCommand, _ reply: KeyValueReply) {
        switch command.info?.name {
        case "SELECT":
            if case .error = reply { return }
            guard reply == .status("OK"), let number = command.arguments.last?.text.flatMap({ Int($0) }) else {
                return isDatabaseKnown = false
            }
            (database, isDatabaseKnown) = (number, true)
        case "AUTH":
            guard reply == .status("OK") else { return }
            // With a password alone it is the user `default`.
            user = command.arguments.count > 2 ? command.arguments[1].display : "default"
        default: break
        }
    }

    private mutating func followTransaction(_ reply: KeyValueReply) {
        let commands = queued ?? []
        let isWhole = isTransactionKnown
        endTransaction()
        switch reply {
        case .null:
            // A watched key had changed, and nothing was run.
            break
        case .list(let replies) where isWhole && replies.count == commands.count:
            for (command, reply) in zip(commands, replies) { apply(command, reply) }
        default:
            isDatabaseKnown = false
        }
    }

    private mutating func followRefusal(of command: KeyValueCommand, _ message: String) {
        switch command.info?.name {
        case "EXEC" where message.hasPrefix("EXECABORT"), "EXEC" where message.contains("without MULTI"),
             "DISCARD" where message.contains("without MULTI"):
            endTransaction()
        case "EXEC" where queued != nil:
            // Redis 6.0 refuses it to a login without the right and keeps the
            // transaction, and answers a write on a new replica with an error
            // that ends it. Nothing was run in both cases.
            isTransactionKnown = false
        default:
            // A refused command is not queued, a refused SELECT or AUTH changes
            // nothing, and a refused DISCARD leaves the transaction open.
            break
        }
    }
}

/// A command together with where it is to run. The question before it names
/// that, and an approval holds only there. One that reaches all databases of
/// the server, or names the ones it changes itself, is shown without a
/// database, which would say the opposite.
struct KeyCommandStep {
    let command: KeyValueCommand
    /// Nil for a command that does the same wherever it runs.
    var prompt: String?
    /// The commands in front of it that wait for EXEC; nil when they are not
    /// known.
    var waiting: [KeyValueCommand]? = []

    var operation: ClassifiedOperation {
        let operation = command.operation
        guard let prompt else { return operation }
        switch operation.effect {
        case .schemaDrop(.server), .serverWide: return operation
        default: break
        }
        return ClassifiedOperation(effect: operation.effect, display: "\(prompt) \(operation.display)", typedName: operation.typedName)
    }

    /// EXEC is what makes the writes that wait for it, and they can have been
    /// queued before read-only mode was turned on, so there it counts as one
    /// of them. Elsewhere it asks nothing: each was asked about when it was
    /// queued.
    func classified(isReadOnly: Bool) -> ClassifiedOperation {
        guard isReadOnly, command.info?.name == "EXEC" else { return operation }
        guard let waiting else { return ClassifiedOperation(effect: .unknown, display: operation.display) }
        let write = waiting.map(\.operation).first { ReadOnlyMode.refusal(of: [$0]) != nil }
        return ClassifiedOperation(effect: write?.effect ?? operation.effect, display: operation.display)
    }
}

extension KeyConsoleState {
    /// Where each of `commands` runs when the ones before it go well. Stops at
    /// one that has to wait.
    func steps(for commands: [KeyValueCommand]) throws(KeyConsoleModel.Refusal) -> [KeyCommandStep] {
        var planned = self
        var steps: [KeyCommandStep] = []
        for command in commands {
            if command.info?.name == "SELECT", command.arguments.count == 2, command.selectedDatabase == nil {
                let name = command.arguments[1].display
                throw KeyConsoleModel.Refusal(message: L("SELECT takes the number of a database, and “\(name)” is none. Nothing was run."))
            }
            if let obstacle = planned.obstacle(to: command) { throw KeyConsoleModel.Refusal(message: obstacle) }
            let waiting: [KeyValueCommand]? = planned.isTransactionKnown ? planned.queued ?? [] : nil
            steps.append(KeyCommandStep(command: command, prompt: planned.prompt, waiting: waiting))
            planned.follow(command, planned.answerWhenAllIsWell(to: command))
        }
        return steps
    }

    private func answerWhenAllIsWell(to command: KeyValueCommand) -> KeyValueReply {
        let ok = KeyValueReply.status("OK")
        switch command.info?.name {
        case "MULTI", "DISCARD": return ok
        case "EXEC": return .list((queued ?? []).map { _ in ok })
        default: return queued == nil && isTransactionKnown ? ok : .status("QUEUED")
        }
    }
}
