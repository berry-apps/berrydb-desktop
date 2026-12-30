import BerryDriverKit
import Foundation

/// `pg_catalog` hides nothing from a role, see `foreignKeyConstraints`. What
/// is refused here was taken away from the account by an administrator.
extension PostgresIntrospector: RoutineReading {
    public func routines(in scope: SchemaScope) async throws -> RoutineListing {
        let statements = try await routineStatements()
        let functions = try await answer(to: statements.functions(in: scope), columns: 12)
        let triggers = try await answer(to: statements.triggers(in: scope), columns: 8)
        let eventTriggers = try await answer(to: statements.eventTriggers(), columns: 8)
        var isRefused = functions == nil || triggers == nil || eventTriggers == nil
        var gaps: [RoutineGap] = []
        if case .schemas = scope {
            let others = try await answer(to: statements.schemas(outside: scope), columns: 1)
            isRefused = isRefused || others == nil
            let names = (others ?? []).compactMap { $0.text(0) }
            if !names.isEmpty { gaps.append(.outsideScope(names)) }
        }
        if isRefused { gaps.append(.missingRight(nil)) }

        var listing = RoutineListing(entries: [], gaps: gaps, serverIDs: [:])
        let read = try (functions ?? []).compactMap(Self.function)
            + ((triggers ?? []) + (eventTriggers ?? [])).compactMap(Self.trigger)
        for (oid, entry) in read {
            listing.entries.append(entry)
            if listing.serverIDs[entry.id] == nil { listing.serverIDs[entry.id] = oid }
        }
        return listing
    }

    /// To write out a body in the standard form, the server locks every table
    /// in it in the mode ACCESS SHARE until the transaction or the savepoint
    /// ends (`print_function_sqlbody` in
    /// https://github.com/postgres/postgres/blob/REL_18_STABLE/src/backend/utils/adt/ruleutils.c,
    /// the same from version 14 to 19), and an ALTER TABLE of somebody else
    /// waits for that
    /// (https://www.postgresql.org/docs/current/explicit-locking.html). For a
    /// trigger with WHEN it locks the table of the trigger. Measured: such a
    /// function (18.7) and such a trigger (12.22 and 18.7) wait while another
    /// session holds the table, and the other texts neither wait nor leave a
    /// lock.
    ///
    /// So each of the two kinds is read alone in a scope of its own and waits
    /// for a lock only shortly; `locked` says that it was not enough. A call
    /// reads at most `lockingTextsAtOnce` of them. The rest is `notReadYet`,
    /// as are all of them without a scope, where the wait would have no limit.
    /// A later call that asks for these alone reads on.
    public func routineTexts(of routines: [RoutineID], in listing: RoutineListing) async throws -> [RoutineID: RoutineText] {
        guard !routines.isEmpty else { return [:] }
        let statements = try await routineStatements()
        var texts: [RoutineID: RoutineText] = [:]
        let locking = try await readTexts(
            of: routines.filter { $0.kind != .trigger }, in: listing, into: &texts,
            found: statements.functions(named:), all: statements.functionTexts, one: statements.functionText
        ) + readTexts(
            of: routines.filter { $0.kind == .trigger && $0.table != nil }, in: listing, into: &texts,
            found: statements.triggers(named:), all: statements.triggerTexts, one: statements.triggerText
        )
        for (place, routine) in locking.enumerated() {
            try Task.checkCancellation()
            texts[routine.id] = try await place < Self.lockingTextsAtOnce ? textBehindLocks(routine.statement) : Self.notReadYet
        }

        let eventTriggers = routines.filter { $0.kind == .trigger && $0.table == nil }
        guard !eventTriggers.isEmpty else { return texts }
        guard let rows = try await answer(to: statements.eventTriggers(named: eventTriggers), columns: 6) else {
            for id in eventTriggers { texts[id] = Self.refused }
            return texts
        }
        for row in rows {
            guard let id = try Self.id(row, from: 1) else { continue }
            texts[id] = RoutineText(form: .statement, gap: row.text(5).map(RoutineGap.partOfExtension) ?? .notGiven)
        }
        return texts
    }

    private static let refused = RoutineText(form: .statement, gap: .missingRight(nil))
    private static let notReadYet = RoutineText(form: .statement, gap: .notReadYet)
    /// The most in one statement, which has a limit in time.
    private static let textsAtOnce = 500
    /// Each takes five round trips and can wait for every table in it.
    static let lockingTextsAtOnce = 100

    /// Reads the texts that need no lock, and gives back the statements for
    /// the others.
    ///
    /// The members of an extension are in no list, and what was made since is
    /// not in this one. Both are looked for by name.
    private func readTexts(
        of routines: [RoutineID], in listing: RoutineListing, into texts: inout [RoutineID: RoutineText],
        found byName: ([RoutineID]) -> String, all byNumber: ([Int64]) -> String, one alone: (Int64) -> String
    ) async throws -> [(id: RoutineID, statement: String)] {
        var ids: [Int64: RoutineID] = [:]
        for id in routines { if let oid = listing.serverIDs[id] { ids[oid] = id } }

        let unlisted = routines.filter { listing.serverIDs[$0] == nil }
        if !unlisted.isEmpty {
            let asked = Set(unlisted)
            if let rows = try await answer(to: byName(unlisted), columns: 6) {
                for row in rows {
                    guard let oid = row.integer(0) else { throw DriverError.incompleteCatalogAnswer }
                    guard let id = try Self.id(row, from: 1), asked.contains(id) else { continue }
                    if let owner = row.text(5) {
                        texts[id] = RoutineText(form: .statement, gap: .partOfExtension(owner))
                    } else {
                        ids[oid] = id
                    }
                }
            } else {
                for id in asked { texts[id] = Self.refused }
            }
        }

        var locking: [(id: RoutineID, statement: String)] = []
        let oids = ids.keys.sorted()
        for start in stride(from: 0, to: oids.count, by: Self.textsAtOnce) {
            try Task.checkCancellation()
            let chunk = Array(oids[start..<min(start + Self.textsAtOnce, oids.count)])
            guard let rows = try await answer(to: byNumber(chunk), columns: 3, namesSchemas: true) else {
                for oid in chunk { if let id = ids[oid] { texts[id] = Self.refused } }
                continue
            }
            for row in rows {
                guard let oid = row.integer(0), let id = ids[oid] else { throw DriverError.incompleteCatalogAnswer }
                if row.flag(1) {
                    locking.append((id, alone(oid)))
                } else {
                    texts[id] = RoutineText(text: row.text(2), form: .statement)
                }
            }
        }
        return locking
    }

    /// Nil when the routine is gone. The scope is asked for by comparing: one
    /// that could not be opened inside another leaves the other in place,
    /// which would keep the lock and end with the error.
    private func textBehindLocks(_ statement: String) async throws -> RoutineText? {
        let outer = CatalogReadScope.current
        do {
            let rows: [[BerryValue]]? = try await withCatalogReads {
                guard CatalogReadScope.current != outer else { return nil }
                _ = try await connection.queryAll(PostgresRoutineStatements.shortWait)
                return try await connection.queryAll(statement)
            }
            guard let rows else { return Self.notReadYet }
            return rows.first.map { RoutineText(text: $0.text(0), form: .statement) }
        } catch let error as DriverError where error.isRefusal {
            return Self.refused
        } catch DriverError.queryFailed(_, _, let fields?) where fields.code == "55P03" {
            // lock_not_available, https://www.postgresql.org/docs/current/errcodes-appendix.html
            return RoutineText(form: .statement, gap: .locked)
        }
    }

    private func routineStatements() async throws -> PostgresRoutineStatements {
        let version = try await PostgresCatalogReader(connection: connection).version
        guard version > 0 else { throw DriverError.incompleteCatalogAnswer }
        return PostgresRoutineStatements(version: version)
    }

    /// Nil when the account lacks a right. The statement has a scope of its
    /// own, so a refusal leaves the reads around it usable.
    ///
    /// - Parameter namesSchemas: the server leaves out the schema of a type or
    ///   a function that the search path finds, so a text would change with
    ///   the path. With an empty one it names them all. The setting ends with
    ///   the scope; without one there is none.
    private func answer(to sql: String, columns: Int, namesSchemas: Bool = false) async throws -> [[BerryValue]]? {
        let outer = CatalogReadScope.current
        do {
            let rows: [[BerryValue]] = try await withCatalogReads {
                if namesSchemas, CatalogReadScope.current != outer { _ = try await connection.queryAll("SET LOCAL search_path = ''") }
                return try await connection.queryAll(sql)
            }
            return try rows.requiring(columns: columns)
        } catch let error as DriverError where error.isRefusal {
            return nil
        }
    }

    /// `pg_proc.prokind`; a window function is a function.
    private static func kind(_ letter: String) -> RoutineID.Kind {
        switch letter {
        case "a": .aggregate
        case "p": .procedure
        default: .function
        }
    }

    /// From the schema, the name, the kind and the table of a trigger, which
    /// stand in `row` in this order. An event trigger has neither schema nor
    /// table. Nil for a function that was dropped while the statement ran: its
    /// arguments are looked up outside the snapshot of the statement, and NULL
    /// then.
    private static func id(_ row: [BerryValue], from place: Int) throws -> RoutineID? {
        guard let letter = row.text(place + 2) else { throw DriverError.incompleteCatalogAnswer }
        let schema = row.text(place), isTrigger = letter == PostgresRoutineStatements.trigger
        guard isTrigger || schema != nil else { throw DriverError.incompleteCatalogAnswer }
        return row.text(place + 1).map { name in
            RoutineID(
                kind: isTrigger ? .trigger : kind(letter), name: name, database: schema,
                table: row.text(place + 3).map { TableRef(database: schema, name: $0) }
            )
        }
    }

    /// From what `PostgresRoutineStatements.identity(ofObject:)` gives.
    static func routine(identity json: String) throws -> RoutineID? {
        let parts = try JSONDecoder().decode([String?].self, from: Data(json.utf8))
        guard parts.count == 4 else { throw DriverError.incompleteCatalogAnswer }
        return try id(parts.map { $0.map(BerryValue.text) ?? .null }, from: 0)
    }

    private static func function(_ row: [BerryValue]) throws -> (oid: Int64, entry: RoutineEntry)? {
        guard let oid = row.integer(0) else { throw DriverError.incompleteCatalogAnswer }
        guard let id = try Self.id(row, from: 1) else { return nil }
        let facts = RoutineFacts(
            language: row.text(5), runsAs: row.flag(6) ? .owner(row.text(7)) : .caller, settings: try names(row[8]) ?? [], events: []
        )
        return (oid, RoutineEntry(
            id: id, facts: facts, mark: row.text(9), textBytes: row.integer(11).map { Int($0) }, isRebuilt: row.flag(10),
            gap: id.kind == .aggregate ? .notGiven : nil
        ))
    }

    /// Whose rights count is a matter of the function that the trigger calls.
    /// TRUNCATE is no event of `TableTrigger`, so a trigger for it alone has
    /// none, and neither has an event trigger, which DDL statements run. The
    /// server has no function that writes out the latter
    /// (https://www.postgresql.org/docs/current/functions-info.html#FUNCTIONS-INFO-CATALOG).
    private static func trigger(_ row: [BerryValue]) throws -> (oid: Int64, entry: RoutineEntry)? {
        guard let oid = row.integer(0), let enabled = row.text(6) else { throw DriverError.incompleteCatalogAnswer }
        guard let id = try Self.id(row, from: 1) else { return nil }
        let type = row.integer(5)
        guard type != nil || id.table == nil else { throw DriverError.incompleteCatalogAnswer }
        let facts = RoutineFacts(
            settings: [], timing: type.map { $0 & 2 != 0 ? "BEFORE" : $0 & 64 != 0 ? "INSTEAD OF" : "AFTER" },
            events: triggerEvents.filter { (type ?? 0) & $0.bit != 0 }.map(\.event), isDisabled: enabled == "D" || enabled == "R"
        )
        return (oid, RoutineEntry(
            id: id, facts: facts, mark: row.text(7), isRebuilt: id.table != nil, gap: id.table == nil ? .notGiven : nil
        ))
    }
}

extension PostgresIntrospector: RoutineReferenceReading {
    /// The server names what a body in the standard form uses, and nothing of
    /// a body in a string
    /// (https://www.postgresql.org/docs/current/ddl-depend.html). Of the
    /// latter it can name what the default of a parameter or the support
    /// function uses. Nothing says whether a table is read or written.
    ///
    /// Functions that came with the server are not in `pg_depend`
    /// (https://www.postgresql.org/docs/current/catalog-pg-depend.html), and
    /// here only when a trigger calls one. `query_to_xml` is one of them and
    /// builds a statement while it runs, so a function has the gap that its
    /// text was not read, in either form. An aggregate and a trigger have no
    /// body, and no gap. A table of which the body names columns is here with
    /// these alone.
    public func namedReferences(in scope: SchemaScope) async throws -> [RoutineID: RoutineUses]? {
        let statement = try await routineStatements().references(in: scope)
        guard let rows = try await answer(to: statement, columns: 9) else { return nil }
        var found: [RoutineID: RoutineUses] = [:]
        for row in rows {
            guard let id = try Self.id(row, from: 0) else { continue }
            let none = RoutineUses(uses: [], gaps: row.flag(4) ? [] : [.notReadYet])
            guard let home = row.text(5), let title = row.text(6), let part = row.text(7) else {
                if found[id] == nil { found[id] = none }
                continue
            }
            let target: RoutineUse.Target = part == PostgresRoutineStatements.relation
                ? .object(TableRef(database: home, name: title))
                : .routine(RoutineID(kind: Self.kind(part), name: title, database: home))
            let use = RoutineUse(target: target, column: row.text(8), action: id.kind == .trigger ? .calls : .uses, basis: .server)
            // The body and the default of a parameter can name the same. The
            // rows are in order, so the two follow each other.
            if found[id]?.uses.last != use { found[id, default: none].uses.append(use) }
        }
        return found
    }
}

/// What the readings above send. The functions are named with `pg_catalog`,
/// since a search path can put a function of a user before one of the server
/// (https://www.postgresql.org/docs/current/ddl-schemas.html#DDL-SCHEMAS-CATALOG).
struct PostgresRoutineStatements {
    /// `server_version_num`.
    let version: Int64
    private let dialect = PostgresDialect()

    /// These stand where a function has its `prokind`.
    static let relation = "r", trigger = "t"

    /// For the statement of one text. The setting counts for each lock and
    /// not for all together
    /// (https://www.postgresql.org/docs/current/runtime-config-client.html#GUC-LOCK-TIMEOUT).
    static let shortWait = "SELECT pg_catalog.set_config('lock_timeout', '250ms', true), pg_catalog.set_config('search_path', '', true)"

    /// As `objects(in:)` lists it, so under the same search path.
    private static let signature = "p.proname || '(' || pg_catalog.pg_get_function_identity_arguments(p.oid) || ')'"

    /// The schema, the name, the kind and the table of the function or trigger
    /// that a row of `pg_depend` is about, as a JSON array. NULL for all else.
    ///
    /// The function gives the parts of a name and a type that is not
    /// translated
    /// (https://www.postgresql.org/docs/current/functions-info.html#FUNCTIONS-INFO-OBJECT),
    /// and asks for no right to read `pg_proc`. An account can lack that one,
    /// and a statement that reads the table would then give no use of a
    /// column at all.
    static func identity(ofObject row: String) -> String {
        """
        CASE WHEN \(row).classid IN ('pg_catalog.pg_proc'::regclass, 'pg_catalog.pg_trigger'::regclass) THEN (
            SELECT CASE i.type
                WHEN 'trigger' THEN json_build_array(i.object_names[1], i.object_names[3], '\(trigger)'::text, i.object_names[2])
                ELSE json_build_array(
                    i.object_names[1], i.object_names[2] || '(' || pg_catalog.pg_get_function_identity_arguments(\(row).objid) || ')',
                    CASE i.type WHEN 'procedure' THEN 'p'::text WHEN 'aggregate' THEN 'a'::text ELSE 'f'::text END, NULL::text)
                END::text
            FROM pg_catalog.pg_identify_object_as_address(\(row).classid, \(row).objid, 0) i
            WHERE i.object_names IS NOT NULL) END
        """
    }

    /// A body in the standard form came with PostgreSQL 14
    /// (https://www.postgresql.org/docs/14/release-14.html). `prosrc` is empty
    /// then (https://www.postgresql.org/docs/current/catalog-pg-proc.html).
    private var isStandardBody: String { version >= 140_000 ? "p.prosqlbody IS NOT NULL" : "false" }

    private static let isListedFunction = """
        \(PostgresCatalogReader.notOfExtension("pg_proc", "p.oid"))
          AND \(PostgresCatalogReader.notOfType)
        """

    private var isListedTrigger: String {
        let ownOnly = PostgresCatalogReader.andNotCopied(version)
        return """
            NOT t.tgisinternal AND \(PostgresCatalogReader.notOfExtension("pg_trigger", "t.oid"))\(ownOnly.isEmpty ? "" : "\n  \(ownOnly)")
            """
    }

    private static let isListedEventTrigger = PostgresCatalogReader.notOfExtension("pg_event_trigger", "e.oid")

    /// `xmin` is the transaction that wrote the row
    /// (https://www.postgresql.org/docs/current/ddl-system-columns.html).
    /// It stays when a type that the function names is renamed, although the
    /// text changes (measured on 12.22 and 18.7 with the type of a parameter).
    ///
    /// The source of a function in C or of the server is the name of a symbol.
    func functions(in scope: SchemaScope) -> String {
        """
        SELECT p.oid::bigint, n.nspname, \(Self.signature), p.prokind::text, NULL::text, l.lanname, p.prosecdef,
               pg_catalog.pg_get_userbyid(p.proowner), pg_catalog.to_json(p.proconfig)::text, p.xmin::text, \(isStandardBody),
               CASE WHEN p.prokind = 'a' OR l.lanname IN ('c', 'internal') OR \(isStandardBody) THEN NULL
                    ELSE pg_catalog.octet_length(p.prosrc) END
        FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
        JOIN pg_catalog.pg_language l ON l.oid = p.prolang
        WHERE \(PostgresIntrospector.scopeFilter(scope)) AND \(Self.isListedFunction)
        ORDER BY n.nspname, p.proname, p.oid
        """
    }

    func triggers(in scope: SchemaScope) -> String {
        """
        SELECT t.oid::bigint, n.nspname, t.tgname, '\(Self.trigger)', c.relname, t.tgtype, t.tgenabled::text, t.xmin::text
        FROM pg_catalog.pg_trigger t JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE \(PostgresIntrospector.scopeFilter(scope)) AND \(isListedTrigger)
        ORDER BY n.nspname, c.relname, t.tgname
        """
    }

    /// An event trigger belongs to the database, so it is in every scope.
    func eventTriggers() -> String {
        """
        SELECT e.oid::bigint, NULL::text, e.evtname, '\(Self.trigger)', NULL::text, NULL::int, e.evtenabled::text, e.xmin::text
        FROM pg_catalog.pg_event_trigger e
        WHERE \(Self.isListedEventTrigger)
        ORDER BY e.evtname
        """
    }

    /// Only those with something that the list would have.
    func schemas(outside scope: SchemaScope) -> String {
        """
        SELECT n.nspname FROM pg_catalog.pg_namespace n
        WHERE \(PostgresIntrospector.scopeFilter(.allUserSchemas)) AND NOT (\(PostgresIntrospector.scopeFilter(scope)))
          AND (EXISTS (SELECT 1 FROM pg_catalog.pg_proc p WHERE p.pronamespace = n.oid AND \(Self.isListedFunction))
            OR EXISTS (SELECT 1 FROM pg_catalog.pg_trigger t JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
                       WHERE c.relnamespace = n.oid AND \(isListedTrigger)))
        ORDER BY n.nspname
        """
    }

    private static func extensionName(_ catalog: String, _ oid: String) -> String {
        """
        (SELECT x.extname::text FROM pg_catalog.pg_depend d JOIN pg_catalog.pg_extension x ON x.oid = d.refobjid
                WHERE d.classid = '\(catalog)'::regclass AND d.objid = \(oid) AND d.deptype = 'e' LIMIT 1)
        """
    }

    func functions(named routines: [RoutineID]) -> String {
        let names = routines.map { "(\(dialect.stringLiteral($0.database ?? "public")), \(dialect.stringLiteral($0.name)))" }
        return """
            SELECT p.oid::bigint, n.nspname, \(Self.signature), p.prokind::text, NULL::text,
                   \(Self.extensionName("pg_proc", "p.oid"))
            FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
            WHERE (n.nspname, \(Self.signature)) IN (\(names.joined(separator: ", ")))
            """
    }

    func triggers(named routines: [RoutineID]) -> String {
        let names = routines.map { routine in
            let parts = [routine.table?.database ?? "public", routine.table?.name ?? "", routine.name]
            return "(\(parts.map { dialect.stringLiteral($0) }.joined(separator: ", ")))"
        }
        return """
            SELECT t.oid::bigint, n.nspname, t.tgname, '\(Self.trigger)', c.relname, NULL::text
            FROM pg_catalog.pg_trigger t JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE NOT t.tgisinternal AND (n.nspname, c.relname, t.tgname) IN (\(names.joined(separator: ", ")))
            """
    }

    func eventTriggers(named routines: [RoutineID]) -> String {
        """
        SELECT e.oid::bigint, NULL::text, e.evtname, '\(Self.trigger)', NULL::text,
               \(Self.extensionName("pg_event_trigger", "e.oid"))
        FROM pg_catalog.pg_event_trigger e
        WHERE e.evtname IN (\(routines.map { dialect.stringLiteral($0.name) }.joined(separator: ", ")))
        """
    }

    /// Without those that need a lock, which it only marks.
    ///
    /// `pg_get_functiondef` is an error for an aggregate. CASE does not
    /// evaluate what it does not need
    /// (https://www.postgresql.org/docs/current/functions-conditional.html).
    func functionTexts(_ oids: [Int64]) -> String {
        """
        SELECT p.oid::bigint, \(isStandardBody),
               CASE WHEN p.prokind = 'a' OR \(isStandardBody) THEN NULL ELSE pg_catalog.pg_get_functiondef(p.oid) END
        FROM pg_catalog.pg_proc p WHERE p.oid = ANY(\(Self.array(oids)))
        """
    }

    func functionText(_ oid: Int64) -> String {
        "SELECT pg_catalog.pg_get_functiondef(p.oid) FROM pg_catalog.pg_proc p WHERE p.oid = \(oid)"
    }

    /// As `functionTexts`.
    func triggerTexts(_ oids: [Int64]) -> String {
        """
        SELECT t.oid::bigint, t.tgqual IS NOT NULL, CASE WHEN t.tgqual IS NULL THEN pg_catalog.pg_get_triggerdef(t.oid) END
        FROM pg_catalog.pg_trigger t WHERE t.oid = ANY(\(Self.array(oids)))
        """
    }

    func triggerText(_ oid: Int64) -> String {
        "SELECT pg_catalog.pg_get_triggerdef(t.oid) FROM pg_catalog.pg_trigger t WHERE t.oid = \(oid)"
    }

    private static func array(_ oids: [Int64]) -> String { "ARRAY[" + oids.map(String.init).joined(separator: ", ") + "]::oid[]" }

    /// An aggregate consists of the functions it names and has no body. A
    /// trigger depends on those in its WHEN clause too (`CreateTriggerFiringOn`
    /// in
    /// https://github.com/postgres/postgres/blob/REL_18_STABLE/src/backend/commands/trigger.c).
    func references(in scope: SchemaScope) -> String {
        """
        SELECT n.nspname::text, \(Self.signature), p.prokind::text, NULL::text, p.prokind = 'a', u.home, u.title, u.kind, u.part
        FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
        LEFT JOIN (
            SELECT d.objid, n.nspname::text, \(Self.signature), p.prokind::text, NULL::text
            FROM pg_catalog.pg_depend d JOIN pg_catalog.pg_proc p ON p.oid = d.refobjid
            JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
            WHERE d.classid = 'pg_proc'::regclass AND d.refclassid = 'pg_proc'::regclass AND d.deptype = 'n'
            UNION ALL
            SELECT d.objid, n.nspname::text, c.relname::text, '\(Self.relation)', a.attname::text
            FROM pg_catalog.pg_depend d JOIN pg_catalog.pg_class c ON c.oid = d.refobjid
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            LEFT JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum = d.refobjsubid AND a.attnum > 0
            WHERE d.classid = 'pg_proc'::regclass AND d.refclassid = 'pg_class'::regclass AND d.deptype = 'n'
              AND c.relkind IN ('r', 'p', 'v', 'm', 'f', 'S')
        ) u(id, home, title, kind, part) ON u.id = p.oid
        WHERE \(PostgresIntrospector.scopeFilter(scope)) AND \(Self.isListedFunction)
          AND (p.prokind = 'a' OR u.id IS NOT NULL)
        UNION ALL
        SELECT n.nspname::text, t.tgname::text, '\(Self.trigger)', c.relname::text, true,
               f.nspname::text, \(Self.signature), p.prokind::text, NULL::text
        FROM pg_catalog.pg_trigger t JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        JOIN (
            SELECT own.oid, own.tgfoid FROM pg_catalog.pg_trigger own
            UNION
            SELECT d.objid, d.refobjid FROM pg_catalog.pg_depend d
            WHERE d.classid = 'pg_trigger'::regclass AND d.refclassid = 'pg_proc'::regclass AND d.deptype = 'n'
        ) u(id, called) ON u.id = t.oid
        JOIN pg_catalog.pg_proc p ON p.oid = u.called JOIN pg_catalog.pg_namespace f ON f.oid = p.pronamespace
        WHERE \(PostgresIntrospector.scopeFilter(scope)) AND \(isListedTrigger)
        UNION ALL
        SELECT NULL::text, e.evtname::text, '\(Self.trigger)', NULL::text, true,
               n.nspname::text, \(Self.signature), p.prokind::text, NULL::text
        FROM pg_catalog.pg_event_trigger e JOIN pg_catalog.pg_proc p ON p.oid = e.evtfoid
        JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
        WHERE \(Self.isListedEventTrigger)
        ORDER BY 1, 2, 3, 4, 6, 7, 8, 9
        """
    }
}
