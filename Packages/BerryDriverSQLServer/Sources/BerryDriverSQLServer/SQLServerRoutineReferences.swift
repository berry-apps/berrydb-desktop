import BerryDriverKit

/// The names that the server resolves in the text of a module. It follows
/// neither temporary tables nor what a module puts together while it runs, so
/// this adds to what the text says and does not replace it
/// (https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-views/sys-dm-sql-referenced-entities-transact-sql).
/// Types, XML schema collections and partition functions are left out.
extension SQLServerIntrospector: RoutineReferenceReading, RoutineDetailReading {
    /// The view needs VIEW DEFINITION on the database and SELECT, which by
    /// default only `db_owner` has
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-sql-expression-dependencies-transact-sql).
    /// Without the first, rows would be missing without an error. Behind a
    /// lock of another session this throws: nil would say that the account may
    /// never ask, and an empty answer that no name was found.
    public func namedReferences(in scope: SchemaScope) async throws -> [RoutineID: RoutineUses]? {
        guard try await mayViewDefinitions() else { return nil }
        do {
            let waits = LockWaits()
            return try Self.namedUses(from: await read(Self.namedReferencesSQL(in: scope), waits))
        } catch let error as DriverError where error.isRefusal {
            return nil
        }
    }

    public func references(of routine: RoutineID, knowsText: Bool = false) async throws -> RoutineUses {
        let isOfDatabase = routine.kind == .trigger && routine.table == nil
        let waits = LockWaits()
        let answer = try await collect(Self.referencesSQL(of: routine, isOfDatabase: isOfDatabase, version: connection.version), waits)
        let rows = try answer.rows.requiring(columns: 15)
        var names: [String: Name] = [:]
        // Each once, in the order of the answer.
        let asked = rows.compactMap(Self.nameValues).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        // Behind a lock it is not known what a name stands for, not even that
        // it is not found. So its rows are left out.
        var isLocked = false
        do {
            for start in stride(from: 0, to: asked.count, by: Self.namesAtOnce) {
                let part = Array(asked[start..<min(start + Self.namesAtOnce, asked.count)])
                for row in try await read(Self.namesSQL(part), waits).requiring(columns: 1 + Self.nameColumns) {
                    guard let place = row.integer(0), part.indices.contains(Int(place)) else { continue }
                    names[part[Int(place)]] = Self.name(row, from: 1)
                }
            }
        } catch where Self.isBehindLock(error) {
            isLocked = true
        }
        var found = Self.uses(from: rows, names: names)
        if let gap = answer.gap { found.add(gap) }
        if isLocked { found.add(.locked) }
        if answer.gap == nil {
            if rows.isEmpty {
                found.add(try await reasonForNothing(routine, isOfDatabase: isOfDatabase, waits))
            } else if routine.kind == .procedure, !knowsText, let gap = try await gapOfNumbers(routine, waits) {
                found.add(gap)
            }
        }
        return found.uses
    }

    /// The server names what the first of several procedures `p;1`, `p;2`
    /// uses, and says nothing about the others (SQL Server 2022 and 2025).
    /// Where it does not tell whether there are others, the answer can lack
    /// theirs, and what was read of the first stays.
    private func gapOfNumbers(_ routine: RoutineID, _ waits: LockWaits) async throws -> RoutineGap? {
        do {
            return try await numberedProcedures(where: "object_id = OBJECT_ID(\(Self.quotedName(routine)))", waits).isEmpty ? nil : .notGiven
        } catch where Self.isBehindLock(error) {
            return .locked
        } catch DriverError.queryFailed {
            try Task.checkCancellation()
            return .notGiven
        }
    }

    /// The server gives the same empty answer for a module that uses nothing,
    /// for one that builds its statement while it runs, and, without an error,
    /// to an account that may not see the definition (SQL Server 2022 and
    /// 2025).
    private func reasonForNothing(_ routine: RoutineID, isOfDatabase: Bool, _ waits: LockWaits) async throws -> RoutineGap {
        do {
            let mayView = if isOfDatabase {
                try await mayViewDefinitions()
            } else {
                try await read(Self.rightSQL(on: routine), waits).first?.integer(0) == 1
            }
            return mayView ? .notGiven : .missingRight(Self.viewDefinition)
        } catch where Self.isBehindLock(error) {
            return .locked
        }
    }

    /// The rows that came, also when an error ended the answer. The server
    /// sends error 2020 after the rows of a module with a name that it cannot
    /// resolve
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-views/sys-dm-sql-referenced-entities-transact-sql).
    /// `readCatalog` would drop them. Only the number of an error is kept, as
    /// its words name objects.
    func collect(_ sql: String, _ waits: LockWaits) async throws -> (rows: [[BerryValue]], gap: RoutineGap?) {
        let sql = Self.limited(sql, to: waits.limit())
        var rows: [[BerryValue]] = []
        var isComplete = false
        do {
            for try await event in database.map({ connection.execute(sql, in: $0) }) ?? connection.execute(sql) {
                switch event {
                case .columns: break
                case .rows(let batch): rows += batch
                case .complete: isComplete = true
                }
            }
        } catch DriverError.queryFailed(_, let code, let fields) {
            return (rows, Self.gap(number: code, fields: fields))
        }
        // The stream of a task that was cancelled can end without an error.
        guard isComplete else { throw DriverError.cancelled }
        return (rows, nil)
    }

    static func gap(number: Int32?, fields: ServerErrorFields?) -> RoutineGap {
        number == 2020 ? .columnsNotResolved : RoutineGap.reason(number: number, fields: fields, driver: .sqlserver)
    }

    // MARK: - Statements

    private static func quotedName(_ routine: RoutineID) -> String {
        let dialect = SQLServerDialect()
        return SQLQuoting.unicode([routine.database, routine.name].compactMap { $0 }.map(dialect.quoteIdentifier).joined(separator: "."))
    }

    /// Nothing is joined or sorted here: the server could then gather all rows
    /// before it sends the first, and error 2020 would come in their place.
    /// `is_incomplete` exists since SQL Server 2016 SP2, and is asked from
    /// 2017, version 14. `is_insert_all` exists since 2016, version 13.
    static func referencesSQL(of routine: RoutineID, isOfDatabase: Bool, version: Int64?) -> String {
        """
        SELECT referenced_class, referenced_server_name, referenced_database_name, referenced_schema_name, referenced_entity_name,
               referenced_minor_name, referenced_id, is_caller_dependent, is_ambiguous, is_selected, is_updated, is_select_all,
               is_all_columns_found, \((version ?? 0) >= 14 ? "is_incomplete" : "NULL"), \((version ?? 0) >= 13 ? "is_insert_all" : "NULL")
        FROM sys.dm_sql_referenced_entities(\(quotedName(routine)), N'\(isOfDatabase ? "DATABASE_DDL_TRIGGER" : "OBJECT")')
        """
    }

    static func rightSQL(on routine: RoutineID) -> String { "SELECT \(right(on: quotedName(routine)))" }

    /// At most as many in one statement, as they stand in its text.
    private static let namesAtOnce = 1000

    /// The name in a row of `referencesSQL` as values of `namesSQL`. Nil for
    /// what is no object.
    static func nameValues(_ row: [BerryValue]) -> String? {
        guard row.integer(0) == 1 else { return nil }
        let id = "CONVERT(int, \(row.integer(6).map(String.init) ?? "NULL"))"
        return ([id] + (1...4).map { row.text($0).map(SQLQuoting.unicode) ?? "CONVERT(nvarchar(128), NULL)" }).joined(separator: ", ")
    }

    static func namesSQL(_ names: [String]) -> String {
        """
        SELECT d.place, \(nameList)
        FROM (VALUES
            \(names.enumerated().map { "(\($0.offset), \($0.element))" }.joined(separator: ",\n    "))
        ) d (place, referenced_id, referenced_server_name, referenced_database_name, referenced_schema_name, referenced_entity_name)
        \(namedObject)
        """
    }

    static func namedReferencesSQL(in scope: SchemaScope) -> String {
        """
        SELECT RTRIM(ISNULL(r.type, t.type)), SCHEMA_NAME(r.schema_id), ISNULL(r.name, t.name), SCHEMA_NAME(p.schema_id), p.name,
               CASE WHEN d.referenced_minor_id > 0 THEN COL_NAME(d.referenced_id, d.referenced_minor_id) END,
               d.is_caller_dependent, d.is_ambiguous,
               \(nameList)
        FROM sys.sql_expression_dependencies d
        LEFT JOIN sys.objects r ON d.referencing_class = 1 AND r.object_id = d.referencing_id
        LEFT JOIN sys.objects p ON p.object_id = r.parent_object_id
        LEFT JOIN sys.triggers t ON d.referencing_class = 12 AND t.object_id = d.referencing_id AND t.parent_class = 0 AND t.is_ms_shipped = 0
        \(namedObject)
        WHERE d.referenced_class = 1 AND (t.object_id IS NOT NULL OR (
            r.type IN (\(routineTypes)) AND r.is_ms_shipped = 0 AND \(scopeFilter(scope, schemaColumn: "SCHEMA_NAME(r.schema_id)"))))
        """
    }

    /// What `name(_:from:)` reads of the rows `d`, `y`, `n` and `o` of
    /// `namedObject`.
    private static let nameList = """
        d.referenced_server_name, d.referenced_database_name, d.referenced_schema_name, d.referenced_entity_name, d.referenced_id,
               SCHEMA_NAME(y.schema_id), y.name, PARSENAME(y.base_object_name, 4), PARSENAME(y.base_object_name, 3),
               PARSENAME(y.base_object_name, 2), PARSENAME(y.base_object_name, 1),
               n.database_name, SCHEMA_NAME(o.schema_id), o.name, RTRIM(o.type)
        """
    static let nameColumns = 15

    // MARK: - Rows

    /// What a name in a module stands for.
    struct Name {
        var target: RoutineUse.Target
        /// As the module has it.
        var written: String
        var synonym: String?
        /// The server knows the object and does not show it to this account.
        var isHidden = false

        var isRoutine: Bool { if case .routine = target { true } else { false } }
    }

    /// A name without the parts in front that it does not have.
    private static func written(_ parts: [String?]) -> String {
        parts.drop { $0 == nil }.map { $0 ?? "" }.joined(separator: ".")
    }

    static func name(_ row: [BerryValue], from first: Int) -> Name {
        func text(_ index: Int) -> String? { row.text(first + index) }
        let own = (0...3).map(text), base = (7...10).map(text)
        let isSynonym = text(6) != nil, parts = isSynonym ? base : own
        var name = Name(
            target: .notFound(written(parts)), written: written(own), synonym: isSynonym ? written([text(5), text(6)]) : nil
        )
        // A server comes first: its database can have the name of this one.
        if parts[0] != nil || text(11) != nil {
            name.target = .elsewhere(written(parts))
        } else if let object = text(13), let type = text(14) {
            name.target = routine(type: type, schema: text(12), name: object).map(RoutineUse.Target.routine)
                ?? .object(TableRef(database: text(12), name: object))
        } else if !isSynonym, row.integer(first + 4) != nil {
            // The objects of the server are not in `sys.objects`.
            if let schema = text(2), let object = text(3), serverSchemas.contains(schema.uppercased()) {
                name.target = .object(TableRef(database: schema, name: object))
            } else {
                name.isHidden = true
            }
        }
        return name
    }

    private static let serverSchemas: Set<String> = ["SYS", "INFORMATION_SCHEMA"]

    /// The uses and the gaps, each once and in the order in which they came.
    struct Found {
        private(set) var uses = RoutineUses(uses: [], gaps: [])
        private var seen: Set<RoutineUse> = []

        mutating func add(_ use: RoutineUse) {
            if seen.insert(use).inserted { uses.uses.append(use) }
        }

        mutating func add(_ gap: RoutineGap) {
            if !uses.gaps.contains(gap) { uses.gaps.append(gap) }
        }

        /// A name that the server resolves only while the module runs is no
        /// use when it can be several things and none of them is found.
        mutating func add(
            _ name: Name, column: String?, actions: [RoutineUse.Action], isCallerDependent: Bool, isAmbiguous: Bool,
            allColumns: RoutineUse.AllColumns? = nil
        ) {
            if isCallerDependent || isAmbiguous { add(.dependsOnCaller(name.written)) }
            if name.isHidden { add(.missingRight(SQLServerIntrospector.viewDefinition)) }
            if isAmbiguous, case .notFound = name.target { return }
            for action in actions {
                add(RoutineUse(
                    target: name.target, column: column, action: action, basis: .server, synonym: name.synonym, allColumns: allColumns
                ))
            }
        }
    }

    /// The rows of `referencesSQL`. INSERT, UPDATE, DELETE and MERGE set
    /// `is_updated`. After TRUNCATE, and in a module with a temporary table,
    /// no flag is set: the table is used, and how is not known. The table that
    /// SELECT INTO makes is not in the answer. (SQL Server 2022 and 2025.)
    static func uses(from rows: [[BerryValue]], names: [String: Name]) -> Found {
        var found = Found()
        // A row of a column can say more than the one of its table.
        func isFlagged(_ row: [BerryValue]) -> Bool { (9...11).contains { row.flag($0) } }
        let flagged = Set(rows.filter(isFlagged).compactMap(nameValues))
        for row in rows {
            guard let values = nameValues(row), let name = names[values] else { continue }
            let isCallerDependent = row.flag(7)
            var actions: [RoutineUse.Action] = []
            if row.flag(10) { actions.append(.writes) }
            if row.flag(9) || row.flag(11) { actions.append(.reads) }
            // Only a module in EXECUTE depends on the caller, and a called
            // module has no columns that could be missing.
            let isCall = !isFlagged(row) && (name.isRoutine || isCallerDependent)
            if isCall {
                actions = [.calls]
            } else if actions.isEmpty, row.text(5) != nil || !flagged.contains(values) {
                actions = [.uses]
            }
            found.add(
                name, column: row.text(5), actions: actions, isCallerDependent: isCallerDependent, isAmbiguous: row.flag(8),
                allColumns: isCall ? nil : allColumns(row)
            )
            if row.flag(13) || (row[12] == .bool(false) && !isCall) { found.add(.columnsNotResolved) }
        }
        return found
    }

    /// The row of an object says whether all its columns are used without
    /// their names, and those of the columns do not. An older server has no
    /// `is_insert_all`, so there any write can be such an INSERT.
    private static func allColumns(_ row: [BerryValue]) -> RoutineUse.AllColumns? {
        guard row.text(5) == nil else { return nil }
        if row.flag(11) || row.flag(14) { return .used }
        return row.flag(10) && row[14] == .null ? .notKnown : nil
    }

    /// The rows of `namedReferencesSQL`, which do not tell reading from
    /// writing.
    static func namedUses(from rows: [[BerryValue]]) throws -> [RoutineID: RoutineUses] {
        var found: [RoutineID: Found] = [:]
        for row in try rows.requiring(columns: 8 + nameColumns) {
            guard let type = row.text(0), let own = row.text(2),
                  let id = routine(type: type, schema: row.text(1), name: own, tableSchema: row.text(3), table: row.text(4))
            else { continue }
            let name = Self.name(row, from: 8), isCallerDependent = row.flag(6)
            found[id, default: Found()].add(
                name, column: row.text(5), actions: [name.isRoutine || isCallerDependent ? .calls : .uses],
                isCallerDependent: isCallerDependent, isAmbiguous: row.flag(7)
            )
        }
        return found.mapValues(\.uses)
    }
}
