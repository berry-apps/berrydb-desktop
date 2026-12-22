import BerryDriverKit

/// What dropping sidebar objects sends to the server, and which objects it
/// leaves alone because the dialect has no statement that names exactly them.
struct DropPlan: Equatable, Sendable {
    let statements: [String]
    let unavailable: [SchemaObject]

    /// The place of a kind in the run. Dropping a table also drops its
    /// triggers and indexes, and a view can keep a table it reads from being
    /// dropped, so those go first whatever order the objects come in.
    /// Functions go after tables: SQL Server keeps a function that a
    /// computed column, a check or a default of a table calls
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/drop-function-transact-sql).
    private static func rank(_ kind: SchemaObjectKind) -> Int {
        switch kind {
        case .trigger: 0
        case .index: 1
        case .view: 2
        case .procedure: 3
        case .table: 4
        case .function: 5
        }
    }

    init(dropping objects: [SchemaObject], dialect: any SQLDialect) {
        var statements: [String] = []
        var unavailable: [SchemaObject] = []
        let ordered = objects.enumerated().sorted {
            (Self.rank($0.element.kind), $0.offset) < (Self.rank($1.element.kind), $1.offset)
        }
        for (_, object) in ordered {
            let ref = TableRef(database: object.database, name: object.name)
            if let sql = dialect.dropObjectSQL(kind: object.kind, ref: ref) {
                statements.append(sql)
            } else {
                unavailable.append(object)
            }
        }
        self.statements = statements
        self.unavailable = unavailable
    }

    /// The most names listed for one kind: a schema can hold hundreds of
    /// functions, and an alert that lists them all does not fit the screen.
    private static let listedNames = 20

    /// The objects left alone, grouped by kind, each group with its reason.
    /// Nil when there are none.
    var unavailableMessage: String? {
        let kinds = Set(unavailable.map(\.kind)).sorted { Self.rank($0) < Self.rank($1) }
        let groups = kinds.map { kind in
            let names = unavailable.filter { $0.kind == kind }.map(\.qualifiedName)
            var list = names.prefix(Self.listedNames).joined(separator: "\n")
            if names.count > Self.listedNames {
                list = L("\(list) and \(names.count - Self.listedNames) more")
            }
            return L("Not dropped:") + "\n" + list + "\n" + Self.unavailableReason(for: kind)
        }
        return groups.isEmpty ? nil : groups.joined(separator: "\n\n")
    }

    /// Why an object of `kind` has no drop statement, short enough for a
    /// context menu.
    static func unavailableReason(for kind: SchemaObjectKind) -> String {
        switch kind {
        case .function, .procedure: L("Needs the exact argument types, which the sidebar does not have")
        case .trigger: L("Needs the name of the trigger's table, which the sidebar does not have")
        case .index: L("Needs the name of the index's table, which the sidebar does not have")
        case .table, .view: L("No statement drops exactly this object on this connection")
        }
    }
}
