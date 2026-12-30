import BerryDriverKit
import BerryDriverTestKit
import Testing

@testable import BerryDriverSQLServer

@Suite("What SQL Server says a module uses")
struct SQLServerRoutineReferencesTests {
    private let procedure = RoutineID(kind: .procedure, name: "p", database: "dbo")
    private let ofDatabase = RoutineID(kind: .trigger, name: "dbtr")

    private func value(_ text: String?) -> BerryValue { text.map { .text($0) } ?? .null }

    /// One row of `sys.dm_sql_referenced_entities`. `flags` are those that are
    /// set, by the end of their names.
    private func row(
        _ entity: String, schema: String? = "dbo", database: String? = nil, server: String? = nil, column: String? = nil,
        id: Int64? = 11, kind: Int64 = 1, _ flags: Set<String> = [], isAllFound: Bool = true
    ) -> [BerryValue] {
        var row: [BerryValue] = [.int(kind), value(server), value(database), value(schema), .text(entity), value(column)]
        row.append(id.map { .int($0) } ?? .null)
        row += ["caller", "ambiguous", "selected", "updated", "all"].map { .bool(flags.contains($0)) }
        return row + [.bool(isAllFound), .bool(flags.contains("incomplete")), .bool(flags.contains("insert"))]
    }

    /// The fifteen columns of a resolved name. `synonym` is its schema, its
    /// name, and the four parts of what it stands for.
    private func resolved(
        _ own: [String?], id: Int64? = 11, synonym: [String?] = [nil, nil, nil, nil, nil, nil], database: String? = nil,
        schema: String? = nil, object: String? = nil, type: String? = nil
    ) -> [BerryValue] {
        var row = own.map(value)
        row.append(id.map { .int($0) } ?? .null)
        return row + (synonym + [database, schema, object, type]).map(value)
    }

    private func name(_ row: [BerryValue]) -> SQLServerIntrospector.Name { SQLServerIntrospector.name(row, from: 0) }

    /// The uses that `rows` name when each stands for `target`.
    private func uses(_ rows: [[BerryValue]], _ target: SQLServerIntrospector.Name) -> RoutineUses {
        let names = rows.compactMap(SQLServerIntrospector.nameValues).map { ($0, target) }
        return SQLServerIntrospector.uses(from: rows, names: Dictionary(names, uniquingKeysWith: { first, _ in first })).uses
    }

    private func table(_ name: String) -> RoutineUse.Target { .object(TableRef(database: "dbo", name: name)) }
    private var known: SQLServerIntrospector.Name {
        name(resolved([nil, nil, "dbo", "t"], schema: "dbo", object: "t", type: "U"))
    }

    // MARK: - Statements

    private static let columns = """
        SELECT referenced_class, referenced_server_name, referenced_database_name, referenced_schema_name, referenced_entity_name,
               referenced_minor_name, referenced_id, is_caller_dependent, is_ambiguous, is_selected, is_updated, is_select_all,
               is_all_columns_found
        """

    @Test func aTriggerOfTheDatabaseIsAskedByItsClass() {
        #expect(SQLServerIntrospector.referencesSQL(of: ofDatabase, isOfDatabase: true, version: 14) == """
            \(Self.columns), is_incomplete, is_insert_all
            FROM sys.dm_sql_referenced_entities(N'[dbtr]', N'DATABASE_DDL_TRIGGER')
            """)
        #expect(SQLServerIntrospector.referencesSQL(of: procedure, isOfDatabase: false, version: 13) == """
            \(Self.columns), NULL, is_insert_all
            FROM sys.dm_sql_referenced_entities(N'[dbo].[p]', N'OBJECT')
            """)
        #expect(SQLServerIntrospector.referencesSQL(of: procedure, isOfDatabase: false, version: 12) == """
            \(Self.columns), NULL, NULL
            FROM sys.dm_sql_referenced_entities(N'[dbo].[p]', N'OBJECT')
            """)
    }

    @Test func aBracketAndAQuoteInANameAreEscaped() {
        let odd = RoutineID(kind: .procedure, name: "a]b'c", database: "s]'")
        let quoted = "N'[s]]''].[a]]b''c]'"
        #expect(SQLServerIntrospector.referencesSQL(of: odd, isOfDatabase: false, version: nil)
            .hasSuffix("FROM sys.dm_sql_referenced_entities(\(quoted), N'OBJECT')"))
        #expect(SQLServerIntrospector.rightSQL(on: odd) == """
            SELECT ISNULL(HAS_PERMS_BY_NAME(\(quoted), 'OBJECT', 'VIEW DEFINITION'), \
            HAS_PERMS_BY_NAME(DB_NAME(), 'DATABASE', 'VIEW DEFINITION'))
            """)
        #expect(SQLServerIntrospector.nameValues(row("a]b'c", schema: nil, id: nil)) == "CONVERT(int, NULL), CONVERT(nvarchar(128), NULL), "
            + "CONVERT(nvarchar(128), NULL), CONVERT(nvarchar(128), NULL), N'a]b''c'")
    }

    private static let names = """
        d.referenced_server_name, d.referenced_database_name, d.referenced_schema_name, d.referenced_entity_name, d.referenced_id,
               SCHEMA_NAME(y.schema_id), y.name, PARSENAME(y.base_object_name, 4), PARSENAME(y.base_object_name, 3),
               PARSENAME(y.base_object_name, 2), PARSENAME(y.base_object_name, 1),
               n.database_name, SCHEMA_NAME(o.schema_id), o.name, RTRIM(o.type)
        """

    private static let joins = """
        LEFT JOIN sys.synonyms y ON y.object_id = d.referenced_id
            CROSS APPLY (
                SELECT NULLIF(CASE WHEN y.object_id IS NULL THEN d.referenced_database_name
                                   ELSE PARSENAME(y.base_object_name, 3) END, DB_NAME()) AS database_name,
                       CASE WHEN y.object_id IS NULL THEN d.referenced_schema_name
                            ELSE PARSENAME(y.base_object_name, 2) END AS schema_name,
                       CASE WHEN y.object_id IS NULL THEN d.referenced_entity_name
                            ELSE PARSENAME(y.base_object_name, 1) END AS entity_name
            ) n
            LEFT JOIN sys.objects o ON n.database_name IS NULL AND o.object_id = ISNULL(
                CASE WHEN y.object_id IS NULL THEN d.referenced_id END,
                OBJECT_ID(ISNULL(QUOTENAME(n.schema_name) + '.', '') + QUOTENAME(n.entity_name))
            )
        """

    @Test func theNamesAreResolvedInAStatementOfTheirOwn() {
        #expect(SQLServerIntrospector.namesSQL(["CONVERT(int, 1), N'a'", "CONVERT(int, 2), N'b'"]) == """
            SELECT d.place, \(Self.names)
            FROM (VALUES
                (0, CONVERT(int, 1), N'a'),
                (1, CONVERT(int, 2), N'b')
            ) d (place, referenced_id, referenced_server_name, referenced_database_name, referenced_schema_name, referenced_entity_name)
            \(Self.joins)
            """)
    }

    @Test func allNamesAreAskedInOneStatement() {
        #expect(SQLServerIntrospector.namedReferencesSQL(in: .schemas(["it's"])) == """
            SELECT RTRIM(ISNULL(r.type, t.type)), SCHEMA_NAME(r.schema_id), ISNULL(r.name, t.name), SCHEMA_NAME(p.schema_id), p.name,
                   CASE WHEN d.referenced_minor_id > 0 THEN COL_NAME(d.referenced_id, d.referenced_minor_id) END,
                   d.is_caller_dependent, d.is_ambiguous,
                   \(Self.names)
            FROM sys.sql_expression_dependencies d
            LEFT JOIN sys.objects r ON d.referencing_class = 1 AND r.object_id = d.referencing_id
            LEFT JOIN sys.objects p ON p.object_id = r.parent_object_id
            LEFT JOIN sys.triggers t ON d.referencing_class = 12 AND t.object_id = d.referencing_id AND t.parent_class = 0 AND t.is_ms_shipped = 0
            \(Self.joins)
            WHERE d.referenced_class = 1 AND (t.object_id IS NOT NULL OR (
                r.type IN ('P', 'FN', 'IF', 'TF', 'TR', 'PC', 'FS', 'FT', 'TA', 'AF') AND r.is_ms_shipped = 0 \
            AND SCHEMA_NAME(r.schema_id) IN ('it''s')))
            """)
    }

    // MARK: - An answer without rows

    /// The stub answers without a row, also about the right.
    @Test func anEmptyAnswerDoesNotSayNone() async throws {
        let (procedure, ofDatabase) = (self.procedure, self.ofDatabase)
        try await withStubIntrospector { introspector in
            let heard = try await statementsHeard {
                let uses = try await introspector.references(of: procedure)
                #expect(uses == RoutineUses(uses: [], gaps: [.missingRight("VIEW DEFINITION")]))
            }
            #expect(heard == [
                SQLServerIntrospector.limited(
                    SQLServerIntrospector.referencesSQL(of: procedure, isOfDatabase: false, version: nil), to: 3_000
                ),
                SQLServerIntrospector.limited(SQLServerIntrospector.rightSQL(on: procedure), to: 3_000),
            ])
            let ofTrigger = try await statementsHeard {
                let uses = try await introspector.references(of: ofDatabase)
                #expect(uses == RoutineUses(uses: [], gaps: [.missingRight("VIEW DEFINITION")]))
            }
            #expect(ofTrigger == [
                SQLServerIntrospector.limited(
                    SQLServerIntrospector.referencesSQL(of: ofDatabase, isOfDatabase: true, version: nil), to: 3_000
                ),
                "SELECT HAS_PERMS_BY_NAME(DB_NAME(), 'DATABASE', 'VIEW DEFINITION')",
            ])
        }
    }

    /// Without the right the rows would be missing, so they are not asked for.
    @Test func aRefusedListOfReferencesIsNil() async throws {
        try await withStubIntrospector { introspector in
            let heard = try await statementsHeard {
                let named = try await introspector.namedReferences(in: .allUserSchemas)
                #expect(named == nil)
            }
            #expect(heard == ["SELECT HAS_PERMS_BY_NAME(DB_NAME(), 'DATABASE', 'VIEW DEFINITION')"])
        }
    }

    @Test func errorTwentyTwentyKeepsTheRowsBeforeIt() async throws {
        try await withStubIntrospector { introspector in
            let waits = SQLServerIntrospector.LockWaits()
            let answer = try await introspector.collect("SELECT \(TDSStubServer.Order.rowThenError.rawValue)", waits)
            #expect(answer.rows == [[.int(1)]] && answer.gap == .columnsNotResolved)
            // The connection is as good as before.
            let next = try await introspector.collect("SELECT 1", waits)
            #expect(next.rows.isEmpty && next.gap == nil)
        }
    }

    /// Of an error only the number is kept: its words name an object.
    @Test func anErrorIsAGapWithItsNumber() async throws {
        let failing = RoutineID(kind: .function, name: TDSStubServer.Order.fail.rawValue, database: "dbo")
        try await withStubIntrospector { introspector in
            let uses = try await introspector.references(of: failing)
            #expect(uses == RoutineUses(uses: [], gaps: [.failed(code: "208")]))
        }
    }

    /// The same reasons as for a view. With 601 rows moved while they were
    /// read.
    @Test(arguments: [(2020, .columnsNotResolved), (1222, .locked), (601, .locked), (1205, .failed(code: "1205"))] as [(Int32, RoutineGap)])
    func anErrorHasOneReason(number: Int32, gap: RoutineGap) {
        #expect(SQLServerIntrospector.gap(number: number, fields: ServerErrorFields()) == gap)
        let error = DriverError.queryFailed(message: "", code: number, fields: ServerErrorFields())
        #expect(SQLServerIntrospector.isBehindLock(error) == (gap == .locked))
    }

    @Test func aRefusalIsAMissingRight() {
        var fields = ServerErrorFields()
        fields.isRefusal = true
        #expect(SQLServerIntrospector.gap(number: 229, fields: fields) == .missingRight(nil))
    }

    @Test func aLockIsNoFault() async throws {
        let procedure = self.procedure
        try await withStubIntrospector(script: { $0.contains("dm_sql_referenced_entities") ? .lockTimeout : nil }) { introspector in
            let uses = try await introspector.references(of: procedure)
            #expect(uses == RoutineUses(uses: [], gaps: [.locked]))
        }
    }

    /// Behind a lock the name can stand for a table, a view, a synonym or a
    /// module. That it is not found would be a claim.
    @Test func aNameThatCouldNotBeLookedUpIsAGap() async throws {
        let procedure = self.procedure, rows = [row("t", ["updated"])]
        try await withStubIntrospector(script: { sql in
            if sql.contains("dm_sql_referenced_entities") { return .rows(rows) }
            return sql.contains("SELECT d.place") ? .lockTimeout : nil
        }) { introspector in
            let uses = try await introspector.references(of: procedure)
            #expect(uses == RoutineUses(uses: [], gaps: [.locked]))
        }
    }

    /// The server answers for `p;1` alone.
    @Test(arguments: [true, false])
    func othersOfTheSameNameAreAGap(areThere: Bool) async throws {
        let procedure = self.procedure, rows = [row("t", ["updated"])]
        try await withStubIntrospector(script: { sql in
            if sql.contains("dm_sql_referenced_entities") { return .rows(rows) }
            return sql.contains("SELECT OBJECT_ID(") || (areThere && sql.contains("FROM sys.numbered_procedures"))
                ? .rows([[.int(7)]]) : nil
        }) { introspector in
            let uses = try await introspector.references(of: procedure)
            #expect(uses.gaps == (areThere ? [.notGiven] : []))
        }
    }

    /// What was read of the first procedure stays when the server answers the
    /// question for the others with an error. A caller who knows the text does
    /// not have it asked.
    @Test(arguments: [(false, .notGiven), (true, nil)] as [(Bool, RoutineGap?)])
    func aFailedLookForOthersKeepsTheUses(knowsText: Bool, gap: RoutineGap?) async throws {
        let procedure = self.procedure, target = table("t"), rows = [row("t", ["updated"])]
        let names: [[BerryValue]] = [[.int(0)] + resolved([nil, nil, "dbo", "t"], schema: "dbo", object: "t", type: "U")]
        try await withStubIntrospector(script: { sql in
            if sql.contains("dm_sql_referenced_entities") { return .rows(rows) }
            if sql.contains("SELECT d.place") { return .rows(names) }
            return sql.contains("numbered_procedures") ? .failure : nil
        }) { introspector in
            let heard = try await statementsHeard {
                let uses = try await introspector.references(of: procedure, knowsText: knowsText)
                #expect(uses.uses.map(\.target) == [target] && uses.uses.map(\.action) == [.writes])
                #expect(uses.gaps == [gap].compactMap { $0 })
            }
            #expect(heard.contains { $0.contains("numbered_procedures") } == !knowsText)
        }
    }

    // MARK: - Names

    @Test func aSynonymNamesItsTable() {
        let synonym = name(resolved(
            [nil, nil, "dbo", "syn"], synonym: ["dbo", "syn", nil, nil, "sales", "orders"], schema: "sales", object: "orders", type: "U"
        ))
        #expect(synonym.target == .object(TableRef(database: "sales", name: "orders")) && synonym.synonym == "dbo.syn")
        #expect(uses([row("syn", ["selected"])], synonym) == RoutineUses(
            uses: [RoutineUse(target: synonym.target, action: .reads, basis: .server, synonym: "dbo.syn")], gaps: []
        ))
        // The table that it stands for is gone.
        #expect(name(resolved([nil, nil, "dbo", "syn"], synonym: ["dbo", "syn", nil, nil, "sales", "gone"])).target == .notFound("sales.gone"))
    }

    @Test func anotherDatabaseIsNotAKnownTable() {
        #expect(name(resolved([nil, "msdb", "dbo", "sysjobs"], database: "msdb")).target == .elsewhere("msdb.dbo.sysjobs"))
        #expect(name(resolved([nil, "msdb", nil, "sysjobs"], database: "msdb")).target == .elsewhere("msdb..sysjobs"))
        let far = name(resolved([nil, nil, "dbo", "far"], synonym: ["dbo", "far", nil, "msdb", "dbo", "sysjobs"], database: "msdb"))
        #expect(far.target == .elsewhere("msdb.dbo.sysjobs") && far.synonym == "dbo.far")
        // A database of the same name on another server, with a table that
        // this one has too.
        let linked = resolved(["srv", "here", "dbo", "t"], id: nil, schema: "dbo", object: "t", type: "U")
        #expect(name(linked).target == .elsewhere("srv.here.dbo.t"))
    }

    @Test func aNameThatIsNotShownIsAMissingRight() {
        let hidden = name(resolved([nil, nil, "dbo", "secret"]))
        #expect(hidden.isHidden)
        #expect(uses([row("secret", ["selected"])], hidden).gaps == [.missingRight("VIEW DEFINITION")])
        #expect(!name(resolved([nil, nil, "dbo", "gone"], id: nil)).isHidden)
        // `sys.objects` leaves out what belongs to the server.
        let ofServer = name(resolved([nil, nil, "sys", "objects"], id: -385))
        #expect(!ofServer.isHidden && ofServer.target == .object(TableRef(database: "sys", name: "objects")))
    }

    // MARK: - Reading and writing

    @Test func writingIsToldFromReading() {
        #expect(uses([row("t", ["updated"]), row("t", column: "a", ["updated", "selected"]), row("t", column: "b", ["all"])], known)
            == RoutineUses(uses: [
                RoutineUse(target: table("t"), action: .writes, basis: .server),
                RoutineUse(target: table("t"), column: "a", action: .writes, basis: .server),
                RoutineUse(target: table("t"), column: "a", action: .reads, basis: .server),
                RoutineUse(target: table("t"), column: "b", action: .reads, basis: .server),
            ], gaps: []))
    }

    /// Both use each column and name none, so the names of others beside them
    /// do not say that a column is left alone.
    @Test func aUseOfAllColumnsIsKept() {
        #expect(uses([row("t", ["selected", "all"]), row("t", column: "a", ["selected"])], known).uses.map(\.allColumns) == [.used, nil])
        #expect(uses([row("t", ["updated", "insert"])], known).uses.map(\.allColumns) == [.used])
        #expect(uses([row("t", ["updated"]), row("t", ["selected"])], known).uses.map(\.allColumns) == [nil, nil])
        // SQL Server 2014 does not say it of an INSERT.
        let older = [row("t", ["updated"]), row("t", column: "a", ["updated"]), row("t", ["selected"])].map { Array($0.dropLast()) + [.null] }
        #expect(uses(older, known).uses.map(\.allColumns) == [.notKnown, nil, nil])
    }

    /// As after TRUNCATE and beside a temporary table.
    @Test func aTableWithoutAFlagIsUsedAndNotReadInFull() {
        #expect(uses([row("t", isAllFound: false)], known)
            == RoutineUses(uses: [RoutineUse(target: table("t"), action: .uses, basis: .server)], gaps: [.columnsNotResolved]))
        // Its columns say how it is used.
        #expect(uses([row("t"), row("t", column: "a", ["selected"])], known).uses.map(\.action) == [.reads])
        #expect(uses([row("t", ["selected", "incomplete"])], known).gaps == [.columnsNotResolved])
    }

    /// A called module has no columns, so none of them is missing.
    @Test func aModuleIsCalled() {
        let called = name(resolved([nil, nil, "dbo", "q"], schema: "dbo", object: "q", type: "P"))
        let target = RoutineUse.Target.routine(RoutineID(kind: .procedure, name: "q", database: "dbo"))
        #expect(uses([row("q", isAllFound: false)], called)
            == RoutineUses(uses: [RoutineUse(target: target, action: .calls, basis: .server)], gaps: []))
        let rows = name(resolved([nil, nil, "dbo", "f"], schema: "dbo", object: "f", type: "IF"))
        #expect(uses([row("f", ["selected"])], rows).uses.map(\.action) == [.reads])
    }

    @Test func aNameThatDependsOnTheCallerSaysSo() {
        let unknown = name(resolved([nil, nil, nil, "q"], id: nil))
        #expect(uses([row("q", schema: nil, id: nil, ["caller"])], unknown)
            == RoutineUses(uses: [RoutineUse(target: .notFound("q"), action: .calls, basis: .server)], gaps: [.dependsOnCaller("q")]))
        // It can be a column of an XML type as well, so it is no name at all.
        #expect(uses([row("q", schema: nil, id: nil, ["ambiguous"])], unknown) == RoutineUses(uses: [], gaps: [.dependsOnCaller("q")]))
    }

    @Test func aTypeIsNoUse() {
        #expect(uses([row("money_type", kind: 6)], known) == RoutineUses(uses: [], gaps: []))
    }

    @Test func theRowsOfAllModulesAreSortedOutByModule() throws {
        func named(_ type: String, _ module: String, in schema: String?, table: String? = nil, _ target: [BerryValue]) -> [BerryValue] {
            [.text(type), value(schema), .text(module), value(table == nil ? nil : schema), value(table), .null, .bool(false), .bool(false)] + target
        }
        let read = resolved([nil, nil, "dbo", "t"], schema: "dbo", object: "t", type: "U")
        let call = resolved([nil, nil, "dbo", "q"], schema: "dbo", object: "q", type: "P")
        let found = try SQLServerIntrospector.namedUses(from: [
            named("P", "p", in: "dbo", read), named("TR", "dbtr", in: nil, read), named("P", "p", in: "dbo", call), named("P", "p", in: "dbo", read),
            named("TR", "tr", in: "dbo", table: "t", read),
        ])
        let use = RoutineUse(target: table("t"), action: .uses, basis: .server)
        #expect(found == [
            procedure: RoutineUses(uses: [
                use, RoutineUse(target: .routine(RoutineID(kind: .procedure, name: "q", database: "dbo")), action: .calls, basis: .server),
            ], gaps: []),
            ofDatabase: RoutineUses(uses: [use], gaps: []),
            RoutineID(kind: .trigger, name: "tr", database: "dbo", table: TableRef(database: "dbo", name: "t")): RoutineUses(uses: [use], gaps: []),
        ])
        #expect(throws: DriverError.self) { try SQLServerIntrospector.namedUses(from: [[.text("P")]]) }
    }
}
