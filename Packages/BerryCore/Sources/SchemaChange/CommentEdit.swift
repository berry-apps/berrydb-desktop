import BerryDriverKit

/// The comment of one table, view or column, before and after.
public struct CommentEdit: Sendable, Hashable {
    public enum Kind: Sendable, Hashable { case table, view, materializedView }

    public let object: TableRef
    public let kind: Kind
    /// Nil for the comment of the object itself.
    public let column: String?
    /// Nil for no comment, on either side. SQL Server also keeps an empty
    /// one, which is there and has to be updated, not added.
    public let old: String?
    public let new: String?

    public init(object: TableRef, kind: Kind, column: String? = nil, old: String? = nil, new: String? = nil) {
        self.object = object
        self.kind = kind
        self.column = column
        self.old = old
        self.new = new
    }
}

/// Why a comment cannot be written.
public enum CommentObstacle: Error, Equatable {
    case notOnThisServer
    case notForViews
    case tooLong(limit: Int, isBytes: Bool)
    /// MySQL and MariaDB keep comments in `utf8mb3`, which has no characters
    /// above U+FFFF, such as emoji, and store "?" in their place (MySQL
    /// 8.4.13 with a warning, MariaDB 11.8.10 without one).
    case characterNotSupported
    /// Only the first 4,000 characters of the old comment were read, so it
    /// could not be put back.
    case cutOff

    // Only a server knows the ones below, so `CommentPlan.read` finds them.

    case memoryOptimized
    /// The object, or its column, is not in the database.
    case notFound
    /// The server has something in place of the comment that is not one, such
    /// as the error of a damaged table. A new one would replace it unseen.
    case notRead
    /// MySQL and MariaDB: the statement repeats the definition of the column,
    /// and cannot give all of it back for this reason.
    case column(BlockedEdit.Reason)
    /// PostgreSQL lets only the owner write a comment
    /// (https://www.postgresql.org/docs/current/sql-comment.html).
    case notOwner
    /// Such as "ALTER ON [dbo].[orders]".
    case missingPrivilege(String)
}

extension CommentEdit {
    /// What the edit itself tells before a server is asked.
    public func obstacle(on driver: DriverID) -> CommentObstacle? {
        switch driver {
        case .postgres: return nil
        case .mysql:
            guard kind == .table else { return .notForViews }
            // https://dev.mysql.com/doc/refman/8.4/en/create-table.html,
            // https://mariadb.com/docs/server/reference/sql-statements/data-definition/create/create-table
            let limit = column == nil ? 2_048 : 1_024
            let scalars = (new ?? "").unicodeScalars
            if scalars.count > limit { return .tooLong(limit: limit, isBytes: false) }
            return scalars.contains { $0.value > 0xFFFF } ? .characterNotSupported : nil
        case .sqlserver:
            // https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-addextendedproperty-transact-sql
            let limit = 7_500
            if 2 * (new ?? "").utf16.count > limit { return .tooLong(limit: limit, isBytes: true) }
            // The catalog is read as nvarchar(4000), and a varchar can hold
            // 7,500 characters.
            return old?.utf16.count == 4_000 ? .cutOff : nil
        default: return .notOnThisServer
        }
    }

    /// Nil where the server has no such statement, and for a column of MySQL
    /// and MariaDB, whose statement repeats the whole definition:
    /// `TableAlteration` writes that one.
    ///
    /// The dialect of MySQL has to know the `sql_mode` of the session: without
    /// it a text with a backslash gets a form that the server refuses here.
    ///
    /// - Parameter oldMayBeEmpty: whether an `old` of nil can also be an empty
    ///   comment, as in the rules of a table, which have one form for both.
    package func statement(dialect: any SQLDialect, driver: DriverID, oldMayBeEmpty: Bool = false) -> String? {
        switch driver {
        case .postgres:
            var place = dialect.qualifiedName(of: object)
            if let column { place += ".\(dialect.quoteIdentifier(column))" }
            return "COMMENT ON \(column == nil ? postgresKind : "COLUMN") \(place) IS \(new.map { dialect.stringLiteral($0) } ?? "NULL")"
        case .mysql:
            guard kind == .table, column == nil else { return nil }
            // The grammar takes a quoted string alone, not the hexadecimal
            // form of `stringLiteral`
            // (https://dev.mysql.com/doc/refman/8.4/en/alter-table.html).
            return "ALTER TABLE \(dialect.qualifiedName(of: object)) COMMENT = \(dialect.plainQuotedString(new ?? ""))"
        case .sqlserver:
            guard oldMayBeEmpty, old == nil, new != nil, column == nil else { return extendedProperty }
            // An empty property is there, and adding it once more is refused.
            // One with a text, written meanwhile, still is: it would be lost.
            let place = dialect.qualifiedName(of: TableRef(database: object.database ?? "dbo", name: object.name))
            let update = CommentEdit(object: object, kind: kind, old: "", new: new)
            return """
                IF EXISTS (SELECT 1 FROM sys.extended_properties WHERE class = 1 AND major_id = OBJECT_ID(\(SQLQuoting.unicode(place)))
                    AND minor_id = 0 AND name = N'MS_Description' AND ISNULL(CONVERT(nvarchar(4000), value), N'') = N'')
                \(update.extendedProperty)
                ELSE
                \(extendedProperty)
                """
        default: return nil
        }
    }

    private var postgresKind: String {
        switch kind {
        case .table: "TABLE"
        case .view: "VIEW"
        case .materializedView: "MATERIALIZED VIEW"
        }
    }

    /// https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-addextendedproperty-transact-sql
    private var extendedProperty: String {
        var procedure = "sp_updateextendedproperty"
        if old == nil { procedure = "sp_addextendedproperty" }
        if new == nil { procedure = "sp_dropextendedproperty" }
        let value = new.map { ", @value = \(SQLQuoting.unicode($0))" } ?? ""
        let schema = SQLQuoting.unicode(object.database ?? "dbo")
        let type = kind == .table ? "TABLE" : "VIEW"
        var place = "@level0type = N'SCHEMA', @level0name = \(schema), @level1type = N'\(type)', @level1name = \(SQLQuoting.unicode(object.name))"
        if let column { place += ", @level2type = N'COLUMN', @level2name = \(SQLQuoting.unicode(column))" }
        return "EXEC sys.\(procedure) @name = N'MS_Description'\(value), \(place)"
    }
}
