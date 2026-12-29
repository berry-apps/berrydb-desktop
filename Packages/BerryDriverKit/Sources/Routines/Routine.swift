import Foundation

/// Which function, procedure, aggregate or trigger of one database.
public struct RoutineID: Codable, Sendable, Hashable {
    /// Apart from `SchemaObjectKind`, which has no aggregates and has tables.
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case function, procedure, aggregate, trigger
    }

    public let kind: Kind
    /// As `SchemaObject.name`: on PostgreSQL with its arguments, since two
    /// functions can differ in these alone
    /// (https://www.postgresql.org/docs/current/xfunc-overload.html).
    public let name: String
    /// As `SchemaObject.database`. Nil where a file is the whole database.
    public let database: String?
    /// The table of a trigger: two tables of PostgreSQL can each have a
    /// trigger of one name
    /// (https://www.postgresql.org/docs/current/sql-createtrigger.html). Nil for a trigger of the whole database and for
    /// what is no trigger. Always without `catalog`, which the initializer
    /// drops: the routines are those of one database.
    public let table: TableRef?

    public init(kind: Kind, name: String, database: String? = nil, table: TableRef? = nil) {
        self.kind = kind
        self.name = name
        self.database = database
        self.table = table.map { TableRef(database: $0.database, name: $0.name) }
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            kind: try values.decode(Kind.self, forKey: .kind), name: try values.decode(String.self, forKey: .name),
            database: try values.decodeIfPresent(String.self, forKey: .database),
            table: try values.decodeIfPresent(TableRef.self, forKey: .table)
        )
    }
}

/// What the list of the server tells about a routine, without its text. It is
/// compared with an earlier reading and stored, so it holds nothing that
/// changes by itself.
public struct RoutineFacts: Codable, Sendable, Hashable {
    /// Whose rights count while the routine runs.
    public enum RunsAs: Codable, Sendable, Hashable {
        case caller
        /// Nil when the server does not give the name of the owner.
        case owner(String?)
        /// An account that the definition names.
        case account(String)
    }

    /// As the server writes it. Nil when it does not say.
    public var language: String?
    /// Parameters and result. An engine can give them beside a whole
    /// statement, since an account can have the right to these and not to the
    /// text. Nil where the name has the parameters, and when they were not
    /// given.
    public var signature: String?
    /// Nil when the server does not say or has no such choice.
    public var runsAs: RunsAs?
    /// Those that hold while the routine runs, such as `search_path=app` or
    /// `QUOTED_IDENTIFIER OFF`. The value of one can be a password. Empty when
    /// the server lists none for the routine.
    public var settings: [String]
    /// `BEFORE`, `AFTER` or `INSTEAD OF`. Nil for what is no trigger, and when
    /// it is not known.
    public var timing: String?
    /// The statements that run a trigger, each once and in the order of
    /// `allCases`, because the facts are compared as stored text. Others, such
    /// as TRUNCATE, are not in it. So it is empty for a trigger that only
    /// these run, and for what is no trigger.
    public var events: [TableTrigger.Event] {
        didSet { events = Self.inOrder(events) }
    }
    /// Nil when the server does not say, or cannot turn it off.
    public var isDisabled: Bool?

    public init(
        language: String? = nil, signature: String? = nil, runsAs: RunsAs? = nil, settings: [String], timing: String? = nil,
        events: [TableTrigger.Event], isDisabled: Bool? = nil
    ) {
        self.language = language
        self.signature = signature
        self.runsAs = runsAs
        self.settings = settings
        self.timing = timing
        self.events = Self.inOrder(events)
        self.isDisabled = isDisabled
    }

    private static func inOrder(_ events: [TableTrigger.Event]) -> [TableTrigger.Event] {
        TableTrigger.Event.allCases.filter { events.contains($0) }
    }
}

/// One routine in the list of the server.
public struct RoutineEntry: Sendable, Hashable {
    public let id: RoutineID
    public var facts: RoutineFacts
    /// Differs from the one before when the server altered the routine. It
    /// says nothing about the text. Nil where the server has no such sign.
    public var mark: String?
    /// Nil when the server does not say.
    public var changedAt: Date?
    /// The size of the text on the server. Nil when it is not known, which is
    /// not an empty text.
    public var textBytes: Int?
    /// The text has to be read each time: the server makes it anew from its
    /// catalog, so that `mark` does not tell when it changes, or there is no
    /// `mark`.
    public var isRebuilt: Bool
    /// Why there will be no text, where the list tells it already. Nil does
    /// not promise a text.
    public var gap: RoutineGap?

    public init(
        id: RoutineID, facts: RoutineFacts, mark: String? = nil, changedAt: Date? = nil, textBytes: Int? = nil, isRebuilt: Bool,
        gap: RoutineGap? = nil
    ) {
        self.id = id
        self.facts = facts
        self.mark = mark
        self.changedAt = changedAt
        self.textBytes = textBytes
        self.isRebuilt = isRebuilt
        self.gap = gap
    }
}

public struct RoutineListing: Sendable {
    /// Empty when the server lists none, which means that there are none only
    /// when `gaps` is empty too.
    public var entries: [RoutineEntry]
    /// Why some may be missing from the list. Empty when the account sees all
    /// of them.
    public var gaps: [RoutineGap]
    /// `oid` or `object_id`, for the other readings of the same pass. Never
    /// stored. Empty for an engine without such numbers.
    public var serverIDs: [RoutineID: Int64]

    public init(entries: [RoutineEntry], gaps: [RoutineGap], serverIDs: [RoutineID: Int64]) {
        self.entries = entries
        self.gaps = gaps
        self.serverIDs = serverIDs
    }
}

/// The text of a routine, or why there is none.
public struct RoutineText: Codable, Sendable, Hashable {
    /// The whole statement, or the body alone.
    public enum Form: String, Codable, Sendable { case statement, body }

    /// Nil when it was not read or not given, and `gap` says why. An empty
    /// text is one that the server gave.
    public var text: String? {
        didSet { giveReason() }
    }
    public var form: Form
    /// Never nil without a text.
    public var gap: RoutineGap? {
        didSet { giveReason() }
    }

    public init(text: String? = nil, form: Form, gap: RoutineGap? = nil) {
        self.text = text
        self.form = form
        self.gap = gap
        giveReason()
    }

    /// A reason that a later version of the app stored is read as unknown.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            text: try values.decodeIfPresent(String.self, forKey: .text), form: try values.decode(Form.self, forKey: .form),
            gap: try values.decodeIfPresent(StoredRoutineGap.self, forKey: .gap)?.gap
        )
    }

    private mutating func giveReason() {
        if text == nil, gap == nil { gap = .notGiven }
    }
}

// A text can hold a password, and so can a setting or the default of a
// parameter. None of them, and no account, reaches a log by way of a value
// that is printed.

extension RoutineFacts: CustomStringConvertible, CustomReflectable {
    public var description: String { "RoutineFacts" }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

extension RoutineFacts.RunsAs: CustomStringConvertible, CustomReflectable {
    public var description: String {
        switch self {
        case .caller: "caller"
        case .owner: "owner"
        case .account: "account"
        }
    }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

extension RoutineText: CustomStringConvertible, CustomReflectable {
    public var description: String { "RoutineText(\(form.rawValue))" }
    public var customMirror: Mirror { Mirror(self, children: []) }
}
