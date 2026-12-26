import BerryDriverKit
import Foundation

/// A command as its arguments, with what it does and what must not be shown
/// of it.
public struct KeyValueCommand: Sendable, Equatable {
    public let arguments: [KeyValueBytes]

    public init(_ arguments: [KeyValueBytes]) { self.arguments = arguments }

    public var info: KeyValueCommandInfo? { .info(for: arguments) }

    public var takesConnection: Bool { info?.kind == .takesConnection }

    /// The database that `SELECT` asks for; nil for any other command and
    /// where the server would refuse what stands for the number.
    public var selectedDatabase: Int? {
        guard info?.name == "SELECT", arguments.count == 2, let number = arguments[1].text.flatMap({ Int($0) }), number >= 0 else { return nil }
        return number
    }

    /// Upper case words, to look for options.
    private var words: [String] { arguments.map { $0.text?.uppercased() ?? "" } }

    // MARK: What it does

    /// For `ProtectionGate`, which decides whether to ask.
    public var operation: ClassifiedOperation {
        ClassifiedOperation(effect: effect, display: display, typedName: typedName)
    }

    /// Whether it can leave something behind on the server, other than for
    /// its own connection.
    public var changesData: Bool {
        switch effect {
        case .read, .transactionControl, .sessionState: false
        default: true
        }
    }

    private var effect: WriteEffect {
        let words = words
        if words.starts(with: ["DEBUG", "FLUSHALL"]) { return .schemaDrop(.server) }
        guard let info else { return .unknown }
        switch info.name {
        case "GEORADIUS", "GEORADIUSBYMEMBER":
            return words.contains("STORE") || words.contains("STOREDIST") ? .dataWrite(.update, hasTopLevelWhere: true) : .read
        case "SORT":
            return words.contains("STORE") ? .dataWrite(.update, hasTopLevelWhere: true) : .read
        case "GETEX" where words.count == 2:
            return .read
        case "REPLICAOF" where words.suffix(2) == ["NO", "ONE"], "SLAVEOF" where words.suffix(2) == ["NO", "ONE"]:
            return .serverSideEffect
        case "SHUTDOWN" where words.contains("ABORT"), "FAILOVER" where words.contains("ABORT"):
            return .serverSideEffect
        case "ACL LOG" where words.contains("RESET"):
            return .schemaDrop(.records)
        default: break
        }
        switch info.kind {
        case .read: return .read
        case .insert: return .dataWrite(.insert, hasTopLevelWhere: true)
        case .update: return .dataWrite(.update, hasTopLevelWhere: true)
        case .remove: return .dataWrite(.delete, hasTopLevelWhere: true)
        case .dropKeys, .dropKey, .dropCode: return .schemaDrop(.drop)
        case .emptyDatabase: return .schemaDrop(.database)
        case .emptyServer: return .schemaDrop(.server)
        case .swapDatabases: return .serverWide(.swapDatabases)
        case .clearRecords: return .schemaDrop(.records)
        case .server: return .serverSideEffect
        case .endSession: return .sessionControl
        case .stopServer: return .serverWide(.stop)
        case .privilege: return .privilege
        case .dropAccounts: return .accountDrop
        case .procedure: return .procedural
        case .transaction: return .transactionControl
        case .ownSession: return .sessionState
        case .takesConnection: return .unknown
        }
    }

    /// The one key or account it deletes.
    private var typedName: String? {
        switch info?.kind {
        case .dropKeys: arguments.count == 2 ? arguments[1].display : nil
        case .dropKey: arguments.count > 1 ? arguments[1].display : nil
        case .dropAccounts: arguments.count == 3 ? arguments[2].display : nil
        default: nil
        }
    }

    // MARK: What it says

    static let mask = "••••••"

    /// As it can be shown and kept, without passwords.
    public var display: String {
        let secret = secretPlaces
        return arguments.enumerated()
            .map { secret.contains($0) ? Self.mask : $1.quoted(upTo: 1000) }
            .joined(separator: " ")
    }

    public var hasSecrets: Bool { !secretPlaces.isEmpty }

    /// `text` from the server, which can repeat the arguments it was sent.
    public func withoutSecrets(_ text: String) -> String {
        let secrets = secretPlaces.compactMap { arguments[$0].text }.filter { !$0.isEmpty }
        guard !secrets.isEmpty else { return text }
        // For a command it does not know the server repeats the start of the
        // arguments (seen on Valkey 9.2.2), which can be a part of a password.
        if let repeated = text.range(of: "with args beginning with") { return String(text[..<repeated.lowerBound]) + Self.mask }
        return secrets.sorted { $0.count > $1.count }.reduce(text) { $0.replacingOccurrences(of: $1, with: Self.mask) }
    }

    /// Rather one argument too many than a password too few: whatever stands
    /// where one is expected, or behind it, is hidden.
    private var secretPlaces: Set<Int> {
        let words = words
        guard let name = words.first else { return [] }
        func behind(_ place: Int?) -> Set<Int> {
            guard let place else { return [] }
            return Set(words.indices.dropFirst(place + 1))
        }
        switch name {
        case "AUTH":
            return behind(0)
        case "ACL" where words.count > 1 && words[1] == "SETUSER":
            return Set(words.indices.dropFirst(3).filter { !Self.isPlainRule(words[$0]) })
        case "CONFIG", "SENTINEL", "ACL", "COMMAND", "HELLO", "MODULE", "REPLCONF":
            return behind(words.dropFirst().firstIndex(where: Self.namesSecret))
        case "MIGRATE":
            // The names of the keys come behind the password.
            guard let place = words.dropFirst().firstIndex(where: { $0 == "AUTH" || $0 == "AUTH2" }) else { return [] }
            let keys = words.dropFirst(place + (words[place] == "AUTH" ? 2 : 3)).firstIndex(of: "KEYS") ?? words.count
            return behind(place).filter { $0 < keys }
        default:
            // A name that is only mistyped is no command, and its arguments
            // can be a password all the same.
            guard info == nil else { return [] }
            return Set(name) == Set("AUTH") ? behind(0) : behind(words.dropFirst().firstIndex(where: Self.namesSecret))
        }
    }

    private static func namesSecret(_ word: String) -> Bool {
        ["PASS", "AUTH", "SECRET", "PWD"].contains { word.contains($0) }
    }

    /// A rule of `ACL SETUSER` that holds no password:
    /// https://valkey.io/topics/acl/
    private static func isPlainRule(_ rule: String) -> Bool {
        if let first = rule.first, "+-~&%@()".contains(first) { return true }
        return [
            "ON", "OFF", "NOPASS", "RESETPASS", "RESET", "ALLKEYS", "RESETKEYS", "ALLCHANNELS", "RESETCHANNELS",
            "ALLCOMMANDS", "NOCOMMANDS", "CLEARSELECTORS", "SANITIZE-PAYLOAD", "SKIP-SANITIZE-PAYLOAD",
        ].contains(rule)
    }
}
