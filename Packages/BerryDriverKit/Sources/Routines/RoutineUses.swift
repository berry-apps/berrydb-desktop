/// Why a text, a part of a list or a part of what a routine uses is missing.
///
/// It is stored as JSON under the names of the cases, so these do not change.
/// `StoredRoutineGap` reads one that a later version of the app added as
/// `unknown`.
public enum RoutineGap: Codable, Sendable, Hashable {
    /// The right as the documentation of the engine calls it. Nil when it is
    /// not known which one is missing.
    case missingRight(String?)
    case encrypted
    case tooLong(bytes: Int)
    /// The server answered without it and does not say why.
    case notGiven
    case notReadYet
    /// Another session held a lock that the server needs to give it. A later
    /// reading can have it.
    case locked
    /// The server can give it, and BerryDB does not read this kind.
    case notSupported
    /// Only the code: the words of an error can quote a value. Nil when the
    /// error has none.
    case failed(code: String?)
    /// Written in another language than SQL.
    case otherLanguage(String)
    /// The person turned the keeping of texts off.
    case notKept
    /// Its text can hold a password that cannot be told from the rest, so none
    /// of it is kept or shown.
    case notMasked
    /// Of a list: the schemas that are not read.
    case outsideScope([String])
    case partOfExtension(String)
    /// It builds a statement while it runs.
    case runTimeStatement
    /// The server could not tell all columns.
    case columnsNotResolved
    /// The name that means another object for another caller.
    case dependsOnCaller(String)
    /// It calls a routine that was not read in full.
    case callsUnread(RoutineID)
    /// A later version of the app stored one that this version cannot read.
    case unknown
}

/// Reads a stored gap that this version does not know as `unknown`. A list is
/// read as `[StoredRoutineGap]`, so that one such gap keeps the others and is
/// not lost itself: a list without gaps means that all was read.
package struct StoredRoutineGap: Decodable {
    package let gap: RoutineGap

    package init(from decoder: any Decoder) throws {
        gap = (try? RoutineGap(from: decoder)) ?? .unknown
    }
}

/// One thing that a routine uses.
public struct RoutineUse: Codable, Sendable, Hashable {
    public enum Action: String, Codable, Sendable {
        case reads, writes, calls
        /// It is not known whether it reads or writes.
        case uses
        /// The name stands in the text, and nothing more is known.
        case named
    }

    /// A `TableRef` has no `catalog` here, as in `RoutineID`.
    public enum Target: Codable, Sendable, Hashable {
        case object(TableRef)
        case routine(RoutineID)
        /// Of another database or server, as it is written.
        case elsewhere(String)
        /// None that is known has the name, which is given as it is written.
        case notFound(String)
        case temporary(String)
        /// Several have the name, and the caller decides which one counts.
        case oneOf([TableRef])
    }

    /// Whether the server resolved the name, or it was found in the text.
    public enum Basis: String, Codable, Sendable { case server, text }

    /// A use of every column that names none, as by `SELECT *` or an INSERT
    /// without a list of columns.
    public enum AllColumns: String, Codable, Sendable {
        case used
        /// The server does not say whether there is one.
        case notKnown
    }

    public let target: Target
    /// Nil for the object as a whole.
    public let column: String?
    public let action: Action
    public let basis: Basis
    /// The synonym that leads to `target`. Nil when the routine names it
    /// directly, or when that is not known.
    public var synonym: String?
    /// Nil when nothing points to such a use.
    public var allColumns: AllColumns?

    public init(
        target: Target, column: String? = nil, action: Action, basis: Basis, synonym: String? = nil, allColumns: AllColumns? = nil
    ) {
        self.target = target
        self.column = column
        self.action = action
        self.basis = basis
        self.synonym = synonym
        self.allColumns = allColumns
    }
}

/// What a routine uses, never without what could not be read.
public struct RoutineUses: Codable, Sendable, Hashable {
    /// Empty when nothing was found. That the routine uses nothing follows
    /// only when `gaps` is empty too.
    public var uses: [RoutineUse]
    /// Why some uses may be missing. Empty when all was read.
    public var gaps: [RoutineGap]

    public var isReadInFull: Bool { gaps.isEmpty }

    public init(uses: [RoutineUse], gaps: [RoutineGap]) {
        self.uses = uses
        self.gaps = gaps
    }

    /// Without `gaps` nothing says that the reading was complete, so a value
    /// that lacks them is refused.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        uses = try values.decode([RoutineUse].self, forKey: .uses)
        gaps = try values.decode([StoredRoutineGap].self, forKey: .gaps).map(\.gap)
    }
}

// What stands in a text where a name is expected can be a connection string
// with a password, so a name that led to no known object is not printed.

extension RoutineUse: CustomStringConvertible, CustomReflectable {
    public var description: String { "\(action.rawValue) \(target)" }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

extension RoutineUse.Target: CustomStringConvertible, CustomReflectable {
    public var description: String {
        switch self {
        case .object(let table): "object \(table.name)"
        case .routine(let routine): "\(routine.kind.rawValue) \(routine.name)"
        case .elsewhere: "elsewhere"
        case .notFound: "not found"
        case .temporary: "temporary"
        case .oneOf(let tables): "one of \(tables.count)"
        }
    }
    public var customMirror: Mirror { Mirror(self, children: []) }
}
