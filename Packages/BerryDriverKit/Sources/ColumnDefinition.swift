import Foundation

/// A column as its server would take it back, with what `ColumnInfo` leaves
/// out: a statement that changes one attribute has to repeat the others, or
/// the server resets them.
public struct ColumnDefinition: Sendable, Hashable {
    /// Why no statement of this app can change the column without losing
    /// something of it.
    public enum Obstacle: Sendable, Hashable {
        case generated
        /// The server did not give a part of the definition.
        case unreadable
        /// An attribute or a setting, as the engine calls it.
        case attribute(String)
    }

    public let name: String
    /// With its length or precision.
    public var type: String
    public var isNullable: Bool
    /// As SQL; nil for none.
    public var defaultValue: String?
    /// Only when it is not the usual one of the type or the database.
    public var collation: String?
    /// PostgreSQL: the `SET STORAGE` and `SET COMPRESSION` that differ from
    /// what the type has.
    public var settings: [String] = []
    /// The constraint that holds the default on SQL Server.
    public var defaultConstraint: String?
    public var isDefaultNamedByServer = false
    /// MySQL and MariaDB: the column's own text in SHOW CREATE TABLE.
    package var text: ColumnClauses?
    /// MySQL and MariaDB: a `timestamp NOT NULL` that names no default gets
    /// one, and is set at every update
    /// (https://dev.mysql.com/doc/refman/8.4/en/server-system-variables.html#sysvar_explicit_defaults_for_timestamp).
    public var timestampsAreImplicit = false
    /// MySQL and MariaDB without strict mode: a value the column cannot hold
    /// is stored as another one instead of refused
    /// (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html#sql-mode-strict).
    public var replacesValues = false
    public var obstacle: Obstacle?

    public init(name: String, type: String, isNullable: Bool, defaultValue: String? = nil) {
        self.name = name
        self.type = type
        self.isNullable = isNullable
        self.defaultValue = defaultValue
    }
}

/// An introspector that can read `ColumnDefinition`.
public protocol ColumnDefinitionReading: Introspector {
    /// Empty when the table is not there or its text is not understood.
    func columnDefinitions(of table: TableRef) async throws -> [ColumnDefinition]
}
