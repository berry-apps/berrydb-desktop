import Foundation

/// Database Semantic Graph node/edge model. V1.5
/// covers the structural graph harvested from DB metadata; workload/plan/
/// migration nodes arrive with the harvesters (later chunk).
public enum NodeKind: String, Sendable, Hashable, Codable {
    case database, schema, table, column, index, constraint
    case view, trigger, function, procedure
    case query, plan, migration
 // UI-state only — built fresh per AI tool call
    // from live WorkspaceViewModel state + the bounded workspace_action log.
    // NEVER persisted in the per-table schema store (that stays
    // DB-schema-only so DSG analyzers iterating by profileID aren't mixed
    // with UI nodes).
    case pane, tab, action
}

public enum EdgeKind: String, Sendable, Hashable, Codable {
    // Structural (built from schema metadata).
    case hasColumn      // table → column
    case hasIndex       // table → index
    case references     // FK: child table → parent table
    case derivesFrom    // view → source table
    // Workload / plan / migration (harvested later).
    case joins, reads, writes, usesIndex, migratedBy
    case calls          // routine or view → routine
    /// Routine → table or view, when it is not known whether it reads or
    /// writes.
    case uses
 /// UI-state only: pane → tab containment.
    case hasTab
}

/// A DSG node. `id` is a stable, deterministic key (see `GraphID`).
public struct GraphNode: Sendable, Hashable, Identifiable, Codable {
    public let id: String
    public let kind: NodeKind
    public let name: String
    /// Database/schema the object lives in — nil for SQLite (one file).
    public let database: String?
    /// Free-form harvested attributes (row counts, sizes…), all stringified.
    public var attrs: [String: String]

    public init(id: String, kind: NodeKind, name: String, database: String? = nil, attrs: [String: String] = [:]) {
        self.id = id
        self.kind = kind
        self.name = name
        self.database = database
        self.attrs = attrs
    }
}

/// One column of a foreign key and the column it refers to.
public struct ColumnPair: Sendable, Hashable, Codable {
    public let column: String
    public let referencedColumn: String

    public init(column: String, referencedColumn: String) {
        self.column = column
        self.referencedColumn = referencedColumn
    }
}

/// A directed DSG edge from `src` to `dst`.
public struct GraphEdge: Sendable, Hashable, Codable {
    public let src: String
    public let dst: String
    public let kind: EdgeKind
    /// Multiplicity / confidence (e.g. JOIN frequency). 1 for structural edges.
    public var weight: Double
    public var attrs: [String: String]
    /// The columns of a foreign key, in key order; empty for another kind.
    public let pairs: [ColumnPair]

    public init(
        src: String, dst: String, kind: EdgeKind, weight: Double = 1, attrs: [String: String] = [:], pairs: [ColumnPair] = []
    ) {
        self.src = src
        self.dst = dst
        self.kind = kind
        self.weight = weight
        self.attrs = attrs
        self.pairs = pairs
    }
}

/// Deterministic node identifiers so the same object always maps to one node
/// across refreshes.
public enum GraphID {
    public static func node(_ kind: NodeKind, database: String?, name: String, in container: String? = nil) -> String {
        let db = database ?? ""
        if let container {
            return "\(kind.rawValue):\(db).\(container).\(name)"
        }
        return "\(kind.rawValue):\(db).\(name)"
    }
}
