import BerryDriverKit
import Foundation

/// Per-Session metadata cache — the source for the sidebar and
/// autocomplete; many readers, one writer, hence an actor.
///
/// A read waits while a `TransactionScope` runs on the session: it would
/// become part of that transaction, and on PostgreSQL an error in one
/// aborts it (https://www.postgresql.org/docs/current/tutorial-transactions.html).
/// It does not depend on the user's transaction, so it also runs when that
/// was undone during the wait.
public actor SchemaCatalog {
    let session: Session
    private var cachedObjects: [SchemaObject]?
    /// The database `cachedObjects` was read from, on a connection that can
    /// change its current one.
    public private(set) var listedDatabase: String?
    /// `listedDatabase` of the first list, before the user ran anything: the
    /// profile's own database.
    private var profileDatabase: String??
    /// Whether the last list was of the profile's own database.
    public var listsProfileDatabase: Bool { listedDatabase == (profileDatabase ?? listedDatabase) }
    /// Digital Twin seed: every refresh feeds the snapshot sink.
    private let snapshotSink: (any SchemaSnapshotSink)?

    public init(session: Session, snapshotSink: (any SchemaSnapshotSink)? = nil) {
        self.session = session
        self.snapshotSink = snapshotSink
    }

    /// The engine the metadata is read from.
    public nonisolated var driver: DriverID? { session.config.driver }
    package nonisolated var isReadOnly: Bool { session.protection.isReadOnly }

    public func objects(forceRefresh: Bool = false) async throws -> [SchemaObject] {
        if !forceRefresh, let cachedObjects {
            return cachedObjects
        }
        let (objects, database) = try await list()
        cachedObjects = objects
        listedDatabase = database
        profileDatabase = .some(profileDatabase ?? database)
        // A profile's snapshots are compared with each other, so another
        // database's objects would read as a change of the whole schema.
        if listsProfileDatabase {
            snapshotSink?.recordSnapshot(profileID: session.profileID, objects: objects)
        }
        return objects
    }

    /// The objects of one database and its name. A list takes several
    /// queries, and the editor can run a `USE` between them, so it starts
    /// again when that happens.
    private func list() async throws -> ([SchemaObject], String?) {
        let hold = try await enter()
        defer { hold?.leave() }
        guard let switching = session.connection as? any DatabaseSwitching else {
            return (try await session.connection.introspector.objects(in: nil), nil)
        }
        var attempts = 3
        while true {
            guard let database = try await switching.currentDatabase() else {
                return (try await session.connection.introspector.objects(in: nil), nil)
            }
            if let required = session.requiredDatabase, await !switching.isSameDatabase(required, database) {
                session.onDatabaseChanged?()
                throw DriverError.databaseChanged(expected: required, current: database)
            }
            do {
                let objects = try await switching.introspector(in: database).objects(in: nil)
                guard !switching.objectNamesCarryDatabase else { return (objects, database) }
                return (objects.map {
                    SchemaObject(kind: $0.kind, name: $0.name, database: $0.database, catalog: database)
                }, database)
            } catch DriverError.databaseChanged where attempts > 1 {
                attempts -= 1
            }
        }
    }

    /// Whether the connection has moved to another database since the
    /// objects were listed. False when that cannot be read.
    public func hasMoved() async -> Bool {
        guard cachedObjects != nil, let switching = session.connection as? any DatabaseSwitching,
              let current = try? await switching.currentDatabase()
        else { return false }
        guard let listedDatabase else { return true }
        return await !switching.isSameDatabase(current, listedDatabase)
    }

    /// Whether a name without a database means `object` in a statement run
    /// while `database` is current. True on a connection that cannot change
    /// its database, and false when `database` is not known on one that can.
    public func isReachable(_ object: SchemaObject, from database: String?) async -> Bool {
        guard let switching = session.connection as? any DatabaseSwitching else { return true }
        guard let database, let home = object.catalog ?? object.database else { return false }
        return await switching.isSameDatabase(database, home)
    }

    /// `quietly` keeps a wait out of what the user is told about, for columns
    /// they did not ask for, such as those of completion.
    public func tableDetail(_ ref: TableRef, quietly: Bool = false) async throws -> TableDetail {
        try await read(ref.catalog, quietly: quietly) { try await $0.tableDetail(ref) }
    }

    /// What a rename can give another name in a table that is there now.
    package struct Names: Sendable, Equatable {
        package var columns: Set<String>
        /// Also those of `keys`.
        package var indexes: Set<String> = []
        /// The constraints that have an index of their name.
        package var keys: Set<String> = []
        package var checks: Set<String> = []

        package init(columns: Set<String>) { self.columns = columns }
    }

    /// The names in each of `tables` that is there now.
    ///
    /// - Parameter withConstraints: whether its indexes and constraints are
    ///   read too, which asks the server more.
    package func names(in tables: Set<TableRef>, withConstraints: Bool) async throws -> [TableRef: Names] {
        var found: [TableRef: Names] = [:]
        for table in tables {
            let detail = try await read(table.catalog) { try await $0.tableDetails([table]).first }
            // Not every engine refuses to describe a table that is gone.
            guard let detail, !detail.columns.isEmpty else { continue }
            var names = Names(columns: Set(detail.columns.map(\.name)))
            if withConstraints, let rules = try await rules(of: table) {
                names.indexes = Set(rules.indexes.map(\.name))
                names.keys = Set(rules.constraints.filter { $0.kind != .check }.compactMap(\.name))
                names.checks = Set(rules.constraints.filter { $0.kind == .check }.compactMap(\.name))
            }
            found[table] = names
        }
        return found
    }

    /// The columns no two rows of `table` share, the primary key first. Nil
    /// when the server does not say. Read apart from `tableDetail`, which
    /// leaves them out on the servers with a query for many tables.
    public func uniqueKeys(of table: TableRef) async throws -> [UniqueKey]? {
        try await read(table.catalog) { introspector in
            guard let detail = try await introspector.tableDetails([table]).first, let keys = detail.uniqueKeys else { return nil }
            let primary = Set(detail.columns.filter(\.isPrimaryKey).map(\.name))
            return keys.filter { Set($0.columns) == primary } + keys.filter { Set($0.columns) != primary }
        }
    }

    /// The character set that a new table of `database` has on MySQL and
    /// MariaDB unless it names one. Nil on the other engines, which are not
    /// asked.
    public func characterSetOfNewTables(in database: String?) async throws -> String? {
        guard driver == .mysql else { return nil }
        let query = "SELECT default_character_set_name FROM information_schema.schemata WHERE schema_name = DATABASE()"
        let bound = session.requiring(database: database)
        var found: String?
        for try await event in QueryService.execute(query, on: bound, recordHistory: false, isBackground: true) {
            if case .rows(let rows) = event { found = found ?? rows.first?.first?.displayString }
        }
        return found
    }

    /// The tables whose rows change when all rows of `table` are deleted.
    /// Nil when a foreign key does not say what it does.
    public func dependents(of table: TableRef) async throws -> [DependentTable]? {
        let found = try await read(table.catalog) { introspector in
            try await DependentTable.all(of: table) { try await introspector.foreignKeyConstraints(.touching([$0])) }
        }
        guard found?.isEmpty == false, driver == .sqlite || driver == .libsql else { return found }
        // Off unless a statement of this connection turned it on
        // (https://www.sqlite.org/foreignkeys.html#fk_enable).
        for try await event in QueryService.execute("PRAGMA foreign_keys", on: session, recordHistory: false, isBackground: true) {
            if case .rows(let rows) = event, case .int(0)? = rows.first?.first { return [] }
        }
        return found
    }

    /// The foreign keys of a table and those that refer to it, from any
    /// schema of its database.
    public func keys(touching table: TableRef) async throws -> [ForeignKeyConstraint] {
        let plain = TableRef(database: table.database, name: table.name)
        return try await read(table.catalog) { try await $0.foreignKeyConstraints(.touching([plain])) }
    }

    /// What `TableDetail` leaves out of one table or view, such as comments,
    /// without its foreign keys. Nil when it is gone, and on an engine whose
    /// introspector does not read it.
    package func rules(of table: TableRef) async throws -> TableRules? {
        try await read(table.catalog) { try await Self.rules(of: table, by: $0) }
    }

    /// The same on another connection than the session's own.
    package static func rules(of table: TableRef, by introspector: any Introspector) async throws -> TableRules? {
        guard let reader = introspector as? any TableRulesReading else { return nil }
        // Only the read is bound to the catalog; the answer does not name it.
        let named = TableRef(database: table.database, name: table.name)
        return try await reader.rulesWithoutKeys(of: [named])[named]
    }

    /// The table as the designer edits it.
    public func tableDesign(_ ref: TableRef) async throws -> TableDesign {
        try await read(ref.catalog, quietly: false) { try await TableDesign.load(ref, from: $0) }
    }

    /// quick-info panel — not cached (unlike `objects`/`tableDetail`
    /// via the catalog's normal flow): row count/size are meant to be
    /// refreshed on demand, not stale from the last schema load.
    /// `quietly` as in `tableDetail`.
    public func tableStats(_ ref: TableRef, quietly: Bool = false) async throws -> TableStats {
        try await read(ref.catalog, quietly: quietly) { try await $0.tableStats(ref) }
    }

    /// `quietly` as in `tableDetail`.
    public func ddl(of object: SchemaObject, quietly: Bool = false) async throws -> String {
        try await read(object.catalog, quietly: quietly) { try await $0.ddl(of: object) }
    }

    /// The foreign keys a table has and those that refer to it. Throws
    /// `DriverError.unsupported` on an engine without foreign keys.
    public func foreignKeys(touching table: TableRef) async throws -> [ForeignKeyConstraint] {
        // Only the read is bound to the catalog; no key names it.
        let named = TableRef(database: table.database, name: table.name)
        return try await read(table.catalog) { try await $0.foreignKeyConstraints(.touching([named])) }
    }

    /// Whether the server lists `object` now. It asks the server and leaves
    /// the cached list as it is.
    public func isListed(_ object: SchemaObject) async throws -> Bool {
        try await read(object.catalog) { try await SchemaCatalog.isListed(object, by: $0) }
    }

    /// The same on another connection than the session's own.
    public static func isListed(_ object: SchemaObject, by introspector: any Introspector) async throws -> Bool {
        try await introspector.objects(in: object.database).contains {
            $0.kind == object.kind && $0.name == object.name && $0.database == object.database
        }
    }

    /// Runs what `read` asks this catalog behind a savepoint while a
    /// transaction is open on the session's connection. On PostgreSQL an
    /// error, such as that a table does not exist, would otherwise leave the
    /// whole transaction only able to roll back
    /// (https://www.postgresql.org/docs/current/tutorial-transactions.html).
    /// It has the connection to itself, so no transaction can open between
    /// the look for one and the read.
    public nonisolated func keepingTransaction<Value: Sendable>(
        _ read: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        var options = TransactionScope.Options(recordHistory: false, work: .statement)
        options.joinsOnly = true
        return try await TransactionScope.run(on: session, options: options) { _ -> (Value, TransactionScope.End) in
            (try await read(), .commit)
        }.value
    }

    /// What a backup of `objects` writes besides their rows, or nil on an
    /// engine whose introspector does not describe it.
    func schemaDump(
        of objects: [SchemaObject], wholeDatabase: Bool, forBackup: Bool, in database: String?
    ) async throws -> SchemaDump? {
        try await read(database) {
            try await ($0 as? any SchemaDumping)?.schemaDump(of: objects, wholeDatabase: wholeDatabase, forBackup: forBackup)
        }
    }

    func positions(of dump: SchemaDump, emptyTables: Set<TableRef>, in database: String?) async throws -> [SchemaDump.Entry] {
        try await read(database) {
            try await ($0 as? any SchemaDumping)?.positions(of: dump, emptyTables: emptyTables) ?? []
        }
    }

    /// How INSERT statements for `table` must be written, for rows whose
    /// times without a zone are of `zones` (`QueryStats.timestampZones`).
    public func insertRules(for table: TableRef, rowsIn zones: Set<String> = []) async throws -> TableInsertRules {
        try await read(table.catalog) {
            try await ($0 as? any SchemaDumping)?.insertRules(for: table, rowsIn: zones) ?? TableInsertRules()
        }
    }

    /// How the values of each column are entered, by the column's name in
    /// lower case. Where the types behind the names cannot be read, a column
    /// follows the name of its type, and `isComplete` is false. Without the
    /// checks a column offers no values, and nothing else changes.
    ///
    /// - Parameter offersValues: false where no value can be entered, so that
    ///   the checks are not asked for.
    public func columnInputs(
        of detail: TableDetail, offersValues: Bool = true
    ) async throws -> (byName: [String: ColumnInput], isComplete: Bool) {
        let driver = driver
        var types: [String: ColumnValueType] = [:]
        var isComplete = true
        // SQL Server's catalog names no type with its precision.
        if driver == .sqlserver || (driver == .postgres && detail.columns.contains { CellInput.needsValueType($0.declaredType) }) {
            let read = try await readIfAllowed(detail.ref.catalog) {
                try await ($0 as? any ValueTypeReading)?.valueTypes(in: detail.ref) ?? [:]
            }
            types = read ?? [:]
            isComplete = read != nil
        }
        let inputs = detail.columns.map { column in
            let type = types[column.name]
            let input = ColumnInput(
                catalogType: type?.name ?? column.declaredType, driver: driver, values: type?.labels, isNullable: column.isNullable
            )
            return (column.name.lowercased(), input)
        }
        var byName = Dictionary(inputs) { first, _ in first }
        guard offersValues, let engine = driver else { return (byName, isComplete) }
        let checks: [TableCheck]?
        do {
            checks = try await readIfAllowed(detail.ref.catalog) {
                try await ($0 as? any CheckConditionReading)?.checkConditions(of: detail.ref) ?? []
            }
        } catch DriverError.cancelled {
            // The wait for the connection was given up. The columns were read
            // before that and are worth more than the list.
            checks = nil
        }
        // One that is off allows every value, so it neither offers any nor
        // keeps back what another check allows.
        for check in checks ?? [] where check.isEnforced {
            guard let condition = check.condition, let list = CheckValues.list(in: condition, driver: engine) else { continue }
            // Two names that differ in their case alone have one input.
            let name = list.column.lowercased()
            let columns = detail.columns.filter { $0.name.lowercased() == name }
            guard columns.count == 1, CheckValues.isSame(columns[0].name, list.column, driver: engine) else { continue }
            byName[name]?.offer(list.values)
        }
        return (byName, isComplete)
    }

    /// Nil when the server refused. An error that says nothing about the
    /// table is thrown: the caller reads it again.
    private func readIfAllowed<Value: Sendable>(
        _ database: String?, _ body: @Sendable (any Introspector) async throws -> Value
    ) async throws -> Value? {
        do {
            return try await read(database, body)
        } catch {
            switch error as? DriverError {
            case .databaseChanged, .cancelled: throw error
            default: return nil
            }
        }
    }

    /// What `body` reads of `database` on the session's own connection.
    package func read<Value: Sendable>(
        _ database: String?, quietly: Bool = false, _ body: @Sendable (any Introspector) async throws -> Value
    ) async throws -> Value {
        let hold = try await enter(quietly: quietly)
        defer { hold?.leave() }
        do {
            return try await body(session.requiring(database: database).introspector)
        } catch let error as DriverError {
            if case .databaseChanged = error { session.onDatabaseChanged?() }
            throw error
        }
    }

    private func enter(quietly: Bool = false) async throws -> SessionGate.Hold? {
        session.supportsTransactions
            ? try await session.gate.enter(.statement, alone: false, quietly: quietly) : nil
    }

    public func invalidate() {
        cachedObjects = nil
    }
}
