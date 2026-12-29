import BerryCore
import BerryDriverKit
import BerryStore

/// One difference of a comparison as something a script can do to the target.
public struct SchemaScriptItem: Identifiable, Sendable, Equatable {
    public enum Part: Sendable, Hashable {
        /// The table or view itself.
        case object
        case tableName
        case column(String)
        case columnName(String)
        case columnOrder
        case primaryKey
        /// A unique constraint too, which has the name of its index.
        case index(String)
        case check(String)
        case exclusion(String)
        case foreignKey(String)
        case options
        /// Of the table or view itself.
        case comment
    }

    public enum Action: Sendable, Hashable { case create, change, rename, drop }

    public struct ID: Sendable, Hashable {
        /// The key of the entry in the comparison.
        public let object: SchemaObjectKey
        public let part: Part
        public let action: Action

        public init(object: SchemaObjectKey, part: Part, action: Action) {
            self.object = object
            self.part = part
            self.action = action
        }
    }

    public let id: ID
    /// The name of the part on each side, nil where it is not.
    public let sourceName: String?
    public let targetName: String?
    /// Why it cannot be part of a script.
    public internal(set) var obstacle: SchemaScriptObstacle?
    /// What keeps the way back from making it again as it was.
    public internal(set) var unrestored: SchemaScriptObstacle?
    /// Whether the comparison asks if this and another one are a rename, and
    /// nobody has answered.
    public internal(set) var mayBeRename = false
    /// Those that have to be in the same script.
    public internal(set) var needs: Set<ID> = []

    /// Whether rows or values are gone with it.
    public var deletesData: Bool {
        guard id.action == .drop else { return false }
        return switch id.part {
        case .object: id.object.kind == SchemaObjectKind.table.rawValue
        case .column: true
        default: false
        }
    }

    init(_ id: ID, source: String? = nil, target: String? = nil, obstacle: SchemaScriptObstacle? = nil) {
        self.id = id
        sourceName = source
        targetName = target
        self.obstacle = obstacle
    }
}

/// Why a difference stays out of the script. The UI has the words for it.
public enum SchemaScriptObstacle: Sendable, Hashable {
    /// A part of the definition was not read, or not by its name.
    case notRead(String?)
    /// The source leaves out what the account has no right to, so that
    /// something is missing there does not say that it does not exist.
    case sourceHides
    /// That side was read without the schema, so it is not known what is
    /// there.
    case schemaNotRead(SchemaComparison.Side, String)
    /// A past version or a file as the source lacks a part of the definition.
    case notRecorded
    /// The text holds a password, which is not kept.
    case password
    /// Its statement would have the mark of such a text in it, also where the
    /// target has these characters itself.
    case markInStatement
    case columnOrder
    case generatedColumn
    /// An identity cannot be put on or taken off a column that is there.
    case identity
    /// The default takes its values from a sequence of its own.
    case sequence(String)
    /// SQLite adds no required column without a default.
    case requiredColumn
    /// SQLite adds no column with a default that it has to work out.
    case defaultWorkedOut
    /// A check that is written at its column.
    case columnCheck
    /// SQLite has no statement for it on a table that is there.
    case tableOfFile
    case exclusion
    case unfinishedIndex
    /// The table of that name keeps a foreign key to it on both sides, which
    /// SQLite allows for a table that is not there.
    case stillReferenced(String)
    /// The server does not enforce it, or has not looked at the rows.
    case notEnforced
    /// In the words of the engine.
    case option(String)
    /// The target would read the text as something else, in the `sql_mode`
    /// that it gives a session.
    case otherMeaning(mode: String)
    /// Its partitions are not listed, and would go with it.
    case partitioned
    case materializedView
    case indexedView
    /// Another difference that is needed cannot be part of a script.
    case needs(SchemaScriptItem.ID)
    /// The engine that writes the changes refuses it.
    case blocked(BlockedEdit)
    case noStatement
    /// The table was not read again from the target.
    case tableNotRead
}
