import BerryDriverKit
import Foundation

/// The modules of a database, and why one has no text. An account that has any
/// right on an object sees its name, and needs VIEW DEFINITION, CONTROL,
/// ALTER or TAKE OWNERSHIP for its text
/// (https://learn.microsoft.com/en-us/sql/relational-databases/security/metadata-visibility-configuration).
extension SQLServerIntrospector: RoutineReading {
    /// `sys.objects.type` of the modules and what each is here.
    static let routineKinds: KeyValuePairs<String, RoutineID.Kind> = [
        "P": .procedure, "FN": .function, "IF": .function, "TF": .function, "TR": .trigger,
        "PC": .procedure, "FS": .function, "FT": .function, "TA": .trigger, "AF": .aggregate,
    ]

    /// Those that an assembly of the common language runtime holds. The
    /// catalog has no text of them
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-assembly-modules-transact-sql).
    private static let assemblyTypes: Set<String> = ["PC", "FS", "FT", "TA", "AF"]

    static let routineTypes = routineKinds.map { "'\($0.key)'" }.joined(separator: ", ")

    /// One uncommitted CREATE, ALTER or DROP of another session keeps the list
    /// waiting, whichever module or table it is for. The list is then read
    /// with what is not committed yet, and has the gap `locked`: a module can
    /// be in it that will not stay, and one that is being dropped is missing.
    /// What it says of a module that is locked itself is not known, so that
    /// one has the gap `locked` too and no mark. (SQL Server 2022.) One that
    /// was made and is undone before its details are read has none, and is
    /// left out.
    public func routines(in scope: SchemaScope) async throws -> RoutineListing {
        let waits = LockWaits()
        var gaps: [RoutineGap] = try await mayViewDefinitions() ? [] : [.missingRight(Self.viewDefinition)]
        var isLocked = false
        let modules = try await list(Self.modulesSQL(in: scope, version: connection.version), waits, isLocked: &isLocked)
            .requiring(columns: Self.moduleColumns)
        if let sql = Self.unreadSchemasSQL(scope) {
            let schemas = try await list(sql, waits, isLocked: &isLocked).compactMap { $0.text(0) }
            if !schemas.isEmpty { gaps.append(.outsideScope(schemas)) }
        }
        if isLocked { gaps.append(.locked) }

        var details: [Int64: [BerryValue]] = [:], events: [Int64: [BerryValue]] = [:], missing: [Int64: RoutineGap] = [:]
        let triggers = Set(modules.filter { ["TR", "TA"].contains($0.text(5)) }.compactMap { $0.integer(0) })
        let left = try await Self.readInParts(modules.compactMap { $0.integer(0) }.sorted(), atOnce: Self.modulesAtOnce) { part in
            for row in try await read(Self.detailsSQL(of: part), waits).requiring(columns: Self.detailColumns) {
                if let id = row.integer(0) { details[id] = row }
            }
            let asked = part.filter(triggers.contains)
            guard !asked.isEmpty else { return }
            for row in try await read(Self.eventsSQL(of: asked), waits).requiring(columns: 4) {
                if let id = row.integer(0) { events[id] = row }
            }
        }
        for id in left.locked { missing[id] = .locked }
        for id in left.unread { missing[id] = .notReadYet }
        // Without a right on its text a module still has details. One of an
        // assembly never has.
        func isThere(_ row: [BerryValue]) -> Bool {
            guard isLocked, let id = row.integer(0), let type = row.text(5), !Self.assemblyTypes.contains(type) else { return true }
            return details[id] != nil || missing[id] != nil
        }
        let found = modules.filter(isThere).compactMap { row in
            row.integer(0).flatMap { Self.entry(from: row, details: details[$0], events: events[$0], missing: missing[$0]) }
        }
        return RoutineListing(
            entries: found.map(\.entry), gaps: gaps,
            serverIDs: Dictionary(found.map { ($0.entry.id, $0.serverID) }, uniquingKeysWith: { first, _ in first })
        )
    }

    /// At most as many in one statement, as their ids stand in its text. A
    /// read is stopped between two statements without waiting for either: for
    /// 20,000 modules at once the server took 0.9 s, and 4.3 s for an account
    /// that may only execute them (SQL Server 2022 and 2025, emulated).
    private static let modulesAtOnce = 500

    /// Looks only for what is in `listing`, by its number.
    public func routineTexts(of routines: [RoutineID], in listing: RoutineListing) async throws -> [RoutineID: RoutineText] {
        let entries = Dictionary(listing.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var texts: [RoutineID: RoutineText] = [:]
        var asked: [(routine: RoutineID, serverID: Int64)] = []
        for routine in routines {
            if let gap = entries[routine]?.gap {
                texts[routine] = RoutineText(form: .statement, gap: gap)
            } else if let id = listing.serverIDs[routine] {
                asked.append((routine, id))
            }
        }
        // So that each half covers a range of its own.
        asked.sort { $0.serverID < $1.serverID }
        let waits = LockWaits()
        let left = try await Self.readInParts(asked, atOnce: Self.modulesAtOnce) { part in
            let rows = try await read(Self.textsSQL(of: part.map(\.serverID)), waits)
            func keep(numbered: Set<Int64>) throws {
                let found = try Self.texts(from: rows, numbered: numbered)
                for (routine, id) in part { texts[routine] = found[id] }
            }
            // Before the next statement, which can wait for a lock.
            try keep(numbered: [])
            let procedures = part.filter { $0.routine.kind == .procedure }.map(\.serverID)
            guard !procedures.isEmpty else { return }
            let numbered = try await numberedProcedures(where: Self.isOne(of: procedures), waits)
            if !numbered.isEmpty { try keep(numbered: numbered) }
        }
        for (gap, routines) in [(RoutineGap.locked, left.locked), (.notReadYet, left.unread)] {
            for (routine, _) in routines { texts[routine] = RoutineText(text: texts[routine]?.text, form: .statement, gap: gap) }
        }
        return texts
    }

    // MARK: - Locks

    /// Whether another session held what was asked for. The wait for its lock
    /// takes as long as LOCK_TIMEOUT says
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-lock-timeout-transact-sql).
    static func isBehindLock(_ error: any Error) -> Bool { RoutineGap.reason(for: error, driver: .sqlserver) == .locked }

    /// How long one call waits for locks of other sessions: 15 s from its
    /// start. From then on the server is told not to wait at all, so that what
    /// is not locked is still read. The setting counts for each lock, so the
    /// last statement can end later.
    struct LockWaits {
        private let end: ContinuousClock.Instant

        init(from start: ContinuousClock.Instant = .now) { end = start + .seconds(15) }

        /// The limit of a statement that starts at `now`, in milliseconds.
        func limit(at now: ContinuousClock.Instant = .now) -> Int {
            max(0, min(3_000, Int((end - now) / .milliseconds(1))))
        }
    }

    /// `sql` in a batch of its own, whose settings end with it however it
    /// ends, so that the session keeps those it has
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-statements-transact-sql).
    static func limited(_ sql: String, to milliseconds: Int, uncommitted: Bool = false) -> String {
        let level = uncommitted ? "SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED; " : ""
        return "EXEC sys.sp_executesql " + SQLQuoting.unicode("SET LOCK_TIMEOUT \(milliseconds); " + level + sql)
    }

    func read(_ sql: String, _ waits: LockWaits, uncommitted: Bool = false) async throws -> [[BerryValue]] {
        try await connection.readCatalog(Self.limited(sql, to: waits.limit(), uncommitted: uncommitted), in: database)
    }

    /// Reads a list as `routines(in:)` says. `isLocked` is true from the first
    /// one that had to wait too long.
    private func list(_ sql: String, _ waits: LockWaits, isLocked: inout Bool) async throws -> [[BerryValue]] {
        if !isLocked {
            do {
                return try await read(sql, waits)
            } catch where Self.isBehindLock(error) {
                isLocked = true
            }
        }
        return try await read(sql, waits, uncommitted: true)
    }

    /// Calls `read` with parts of `items`, and again with halves of a part
    /// that ends in a wait for a lock.
    ///
    /// - Returns: `locked` are the items for which the last statement waited,
    ///   and `unread` those that were not asked for again after too many
    ///   waits.
    static func readInParts<Item>(
        _ items: [Item], atOnce size: Int, _ read: ([Item]) async throws -> Void
    ) async throws -> (locked: [Item], unread: [Item]) {
        let parts = stride(from: 0, to: items.count, by: size).map { Array(items[$0..<min($0 + size, items.count)]) }
        let left = try await readInHalves(parts, refusal: { isBehindLock($0) ? true : nil }, read)
        return (left.refused.flatMap(\.items), left.unread)
    }

    // MARK: - Statements

    /// With the range, so that a plan that walks through the view stays away
    /// from locked objects outside of it.
    private static func isOne(of ids: [Int64]) -> String {
        "object_id BETWEEN \(ids.min() ?? 0) AND \(ids.max() ?? 0) AND object_id IN (\(ids.map(String.init).joined(separator: ", ")))"
    }

    /// The schemas with modules that `scope` leaves out. Nil when it leaves
    /// out none.
    static func unreadSchemasSQL(_ scope: SchemaScope) -> String? {
        guard case .schemas = scope else { return nil }
        return """
            SELECT s.name FROM sys.schemas s
            WHERE \(scopeFilter(.allUserSchemas, schemaColumn: "s.name")) AND NOT (\(scopeFilter(scope, schemaColumn: "s.name")))
              AND EXISTS (SELECT 1 FROM sys.objects o WHERE o.schema_id = s.schema_id AND o.type IN (\(routineTypes)) AND o.is_ms_shipped = 0)
            ORDER BY s.name
            """
    }

    /// The modules of the schemas in `scope`, and the triggers of the whole
    /// database. These belong to no schema, so they are part of every scope,
    /// and `sys.objects` leaves them out
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-triggers-transact-sql).
    ///
    /// Only names, dates and what `sys.triggers` says. The length of a text
    /// waits for a lock also in a statement that reads what is not committed
    /// (SQL Server 2022), so `detailsSQL` asks for it.
    ///
    /// `modify_date` is the local time of the server, which names its time
    /// zone since SQL Server 2022, version 16
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/current-timezone-id-transact-sql).
    /// Before that the present offset is taken, so a date on the other side of
    /// a change of the clocks is an hour off. The mark has the date as it is.
    static func modulesSQL(in scope: SchemaScope, version: Int64?) -> String {
        func facts(_ object: String) -> String {
            let changed = (version ?? 0) >= 16
                ? "CONVERT(datetime, \(object).modify_date AT TIME ZONE CURRENT_TIMEZONE_ID() AT TIME ZONE 'UTC')"
                : "DATEADD(SECOND, DATEDIFF(SECOND, GETDATE(), GETUTCDATE()), \(object).modify_date)"
            return """
                RTRIM(\(object).type), CONVERT(varchar(30), \(object).modify_date, 126), \(changed),
                       t.is_disabled, t.is_instead_of_trigger
                """
        }
        return """
            SELECT o.object_id, s.name, o.name, ps.name, p.name, \(facts("o"))
            FROM sys.objects o
            JOIN sys.schemas s ON s.schema_id = o.schema_id
            LEFT JOIN sys.triggers t ON t.object_id = o.object_id
            LEFT JOIN sys.objects p ON p.object_id = o.parent_object_id
            LEFT JOIN sys.schemas ps ON ps.schema_id = p.schema_id
            WHERE o.type IN (\(routineTypes)) AND o.is_ms_shipped = 0 AND \(scopeFilter(scope, schemaColumn: "s.name"))
            UNION ALL
            SELECT t.object_id, NULL, t.name, NULL, NULL, \(facts("t"))
            FROM sys.triggers t WHERE t.parent_class = 0 AND t.is_ms_shipped = 0
            """
    }

    /// What `sys.sql_modules` says of a module, without its text. A module of
    /// an assembly has no row. The right is asked only where a text is missing:
    /// for each of 20,000 procedures it took 0.4 to 1.2 s (SQL Server 2022 and
    /// 2025).
    static func detailsSQL(of ids: [Int64]) -> String {
        """
        SELECT object_id, DATALENGTH(definition), OBJECTPROPERTY(object_id, 'IsEncrypted'), \(rightWithoutText),
               uses_quoted_identifier, uses_ansi_nulls, execute_as_principal_id,
               CASE WHEN execute_as_principal_id > 0 THEN USER_NAME(execute_as_principal_id) END,
               CASE WHEN execute_as_principal_id = -2 THEN USER_NAME(OBJECTPROPERTY(object_id, 'OwnerId')) END
        FROM sys.sql_modules WHERE \(isOne(of: ids))
        """
    }

    static func eventsSQL(of ids: [Int64]) -> String {
        """
        SELECT object_id, MAX(CASE type_desc WHEN 'INSERT' THEN 1 ELSE 0 END), MAX(CASE type_desc WHEN 'UPDATE' THEN 1 ELSE 0 END),
               MAX(CASE type_desc WHEN 'DELETE' THEN 1 ELSE 0 END)
        FROM sys.trigger_events WHERE \(isOne(of: ids)) GROUP BY object_id
        """
    }

    private static let rightWithoutText =
        "CASE WHEN definition IS NULL THEN \(right(on: "QUOTENAME(OBJECT_SCHEMA_NAME(object_id)) + '.' + QUOTENAME(OBJECT_NAME(object_id))")) END"

    /// The first three columns are those of `SQLServerCatalogReader.textsSQL`,
    /// which says why the texts are not sorted. The others say why a text that
    /// the list had is gone: the right was taken away, or the module was made
    /// anew with encryption.
    static func textsSQL(of ids: [Int64]) -> String {
        """
        SELECT 'm' + CONVERT(varchar(12), object_id), DATALENGTH(definition), CONVERT(varbinary(max), definition),
               OBJECTPROPERTY(object_id, 'IsEncrypted'), \(rightWithoutText)
        FROM sys.sql_modules WHERE \(isOne(of: ids))
        """
    }

    /// The procedures with others of the same name and a number, `p;2`. The
    /// server gives the text of the first alone with the name. The other
    /// texts are in `sys.numbered_procedures`, which is documented for
    /// all but Azure SQL Database
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-numbered-procedures-transact-sql).
    func numberedProcedures(where condition: String, _ waits: LockWaits) async throws -> Set<Int64> {
        // The version of every service of Azure, and one that is not known.
        if (connection.version ?? .max) == .max {
            let view = try await read("SELECT OBJECT_ID('sys.numbered_procedures')", waits)
            guard view.first?.integer(0) != nil else { return [] }
        }
        let rows = try await read("SELECT object_id FROM sys.numbered_procedures WHERE \(condition)", waits)
        return Set(rows.compactMap { $0.integer(0) })
    }

    /// The right on the module `name`, an expression, or on the database where
    /// the server does not know the name, as that of a trigger of the whole
    /// database, or does not show it.
    static func right(on name: String) -> String {
        "ISNULL(HAS_PERMS_BY_NAME(\(name), 'OBJECT', '\(viewDefinition)'), HAS_PERMS_BY_NAME(DB_NAME(), 'DATABASE', '\(viewDefinition)'))"
    }

    // MARK: - Rows

    static let moduleColumns = 10
    static let detailColumns = 9

    /// Nil for a type that is no module.
    static func routine(type: String, schema: String?, name: String, tableSchema: String? = nil, table: String? = nil) -> RoutineID? {
        routineKinds.first { $0.key == type }.map {
            RoutineID(kind: $0.value, name: name, database: schema, table: table.map { TableRef(database: tableSchema, name: $0) })
        }
    }

    /// `row` is one of `modulesSQL`, `details` that of `detailsSQL` and
    /// `events` that of `eventsSQL`. `missing` says why there are none.
    ///
    /// The mark holds the length of the text as well: a GRANT leaves the date
    /// as it is and changes the length from none to some (SQL Server 2022),
    /// and a text that became readable has to be read. The server counts two
    /// bytes for each character. `textBytes` counts one, so that a limit on it
    /// means as many letters as on a server that keeps texts in UTF-8.
    static func entry(
        from row: [BerryValue], details: [BerryValue]?, events: [BerryValue]? = nil, missing: RoutineGap? = nil
    ) -> (serverID: Int64, entry: RoutineEntry)? {
        guard let serverID = row.integer(0), let name = row.text(2), let type = row.text(5),
              let id = routine(type: type, schema: row.text(1), name: name, tableSchema: row.text(3), table: row.text(4))
        else { return nil }
        let isAssembly = assemblyTypes.contains(type), details = details ?? [], bytes = details.integer(1)
        // Without the length nothing would tell a change of it later.
        let mark = missing == nil ? row.text(6).map { "\($0)/\(bytes.map(String.init) ?? "-")" } : nil
        var settings: [String] = []
        if details.indices.contains(4), details[4] == .bool(false) { settings.append("QUOTED_IDENTIFIER OFF") }
        if details.indices.contains(5), details[5] == .bool(false) { settings.append("ANSI_NULLS OFF") }
        var facts = RoutineFacts(
            language: isAssembly ? "CLR" : "SQL", runsAs: isAssembly ? nil : runsAs(type, details), settings: settings,
            events: zip(TableTrigger.Event.allCases, 1...3).filter { events?.integer($0.1) == 1 }.map(\.0)
        )
        if case .bool(let isDisabled) = row[8] { facts.isDisabled = isDisabled }
        if case .bool(let isInstead) = row[9] { facts.timing = isInstead ? "INSTEAD OF" : "AFTER" }
        var changedAt: Date?
        if case .timestamp(let date, _) = row[7] { changedAt = date }
        let gap = bytes == nil ? Self.gap(isAssembly: isAssembly, isEncrypted: details.integer(2), mayView: details.integer(3)) : nil
        return (serverID, RoutineEntry(
            id: id, facts: facts, mark: mark, changedAt: changedAt, textBytes: bytes.map { Int($0 / 2) }, isRebuilt: mark == nil,
            gap: isAssembly ? gap : missing ?? gap
        ))
    }

    /// An inline function has no EXECUTE AS
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/execute-as-clause-transact-sql),
    /// and what an assembly has is in a view that Azure SQL Database is not
    /// documented to have. An account that the login may not see has no name.
    /// Where the server holds the text back, an empty number may be held back
    /// as well, so it does not mean the caller.
    private static func runsAs(_ type: String, _ details: [BerryValue]) -> RoutineFacts.RunsAs? {
        guard type != "IF" else { return nil }
        return switch details.integer(6) {
        case .none: details.integer(1) != nil || details.integer(3) == 1 ? .caller : nil
        case .some(-2): .owner(details.text(8))
        default: details.text(7).map(RoutineFacts.RunsAs.account)
        }
    }

    /// Whether a module is encrypted is told without a right on its text. Of a
    /// trigger of the whole database it is never told: the property is for
    /// objects of a schema
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/objectproperty-transact-sql).
    /// Both seen on SQL Server 2022 and 2025.
    static func gap(isAssembly: Bool, isEncrypted: Int64?, mayView: Int64?) -> RoutineGap {
        if isAssembly { return .otherLanguage("CLR") }
        if isEncrypted == 1 { return .encrypted }
        return mayView == 0 ? .missingRight(viewDefinition) : .notGiven
    }

    /// The rows of `textsSQL`.
    static func texts(from rows: [[BerryValue]], numbered: Set<Int64>) throws -> [Int64: RoutineText] {
        let texts = try SQLServerCatalogReader.texts(from: rows)
        var found: [Int64: RoutineText] = [:]
        for row in rows {
            guard let key = row.text(0), let id = Int64(key.dropFirst()) else { continue }
            let text = texts[key], isPart = numbered.contains(id)
            let gap: RoutineGap? = text == nil ? Self.gap(isAssembly: false, isEncrypted: row.integer(3), mayView: row.integer(4)) : isPart ? .notGiven : nil
            found[id] = RoutineText(text: text, form: .statement, gap: gap)
        }
        return found
    }
}
