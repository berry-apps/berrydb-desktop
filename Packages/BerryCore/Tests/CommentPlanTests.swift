import BerryDriverKit
import BerryDriverTestKit
import Foundation
import os
import Testing

@testable import BerryCore
@testable import BerryDriverMySQL

/// Reading, checking and running a change of comments, on scripted answers.
/// What the servers answer is checked by `CommentPlanServerTests`.
@Suite("Comment plan")
struct CommentPlanTests {
    private static let orders = TableRef(database: "sales", name: "orders")
    private static let lines = TableRef(database: "sales", name: "lines")

    private func session(_ driver: DriverID, _ connection: any DriverConnection, isProduction: Bool = false) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: isProduction, config: ConnectionConfig(driver: driver, name: "scripted"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: driver.testDialect,
            driverDisplayName: "Scripted", tunnel: nil, recordHistory: false
        )
    }

    private func edit(_ object: TableRef = Self.orders, _ column: String? = nil, to new: String?) -> CommentEdit {
        CommentEdit(object: object, kind: .table, column: column, new: new)
    }

    // MARK: - PostgreSQL and SQL Server

    /// A row of the catalog. A `comment` of nil is none at all.
    private func row(
        _ place: Int64, _ kind: String = "t", isThere: Bool = true, mayComment: Bool = true, inMemory: Bool = false, isText: Bool = true,
        comment: String? = nil
    ) -> [BerryValue] {
        func flag(_ value: Bool) -> BerryValue { .int(value ? 1 : 0) }
        return [
            .int(place), .text(kind), flag(isThere), flag(mayComment), flag(inMemory), flag(isText), flag(comment != nil),
            comment.map(BerryValue.text) ?? .null,
        ]
    }

    private func catalog(_ rows: [BerryValue]...) -> RecordedConnection.Reply {
        let columns = ["place", "kind", "is_there", "may_comment", "in_memory", "is_text", "has_comment", "comment"]
        return .rows("AS may_comment", columns: columns, rows: rows)
    }

    private func recorded(_ driver: DriverID, _ replies: RecordedConnection.Reply...) -> RecordedConnection {
        RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(driver.testDialect.transactions)] + replies + RecordedConnection.Reply.lockWaits)
    }

    @Test func theServerSaysTheKindAndTheOldComment() async throws {
        let connection = recorded(.postgres, catalog(row(0, "m", comment: "Sums"), row(1, "v"), row(2, comment: "Kept"), row(3, comment: "Gone")))
        let session = session(.postgres, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let sums = TableRef(database: "sales", name: "sums"), open = TableRef(database: "sales", name: "open")

        let plan = try await CommentPlan.read([
            edit(sums, to: "Totals"), edit(open, to: "Open orders"), edit(to: "Kept"), edit(Self.orders, "note", to: ""),
        ], on: session)

        #expect(plan.edits == [
            CommentEdit(object: sums, kind: .materializedView, old: "Sums", new: "Totals"),
            CommentEdit(object: open, kind: .view, new: "Open orders"),
            CommentEdit(object: Self.orders, kind: .table, column: "note", old: "Gone"),
        ])
        #expect(plan.statements.map(\.sql) == [
            #"COMMENT ON MATERIALIZED VIEW "sales"."sums" IS 'Totals'"#,
            #"COMMENT ON VIEW "sales"."open" IS 'Open orders'"#,
            #"COMMENT ON COLUMN "sales"."orders"."note" IS NULL"#,
        ])
        #expect(plan.refused.isEmpty && plan.statements.allSatisfy { $0.risks.isEmpty })
    }

    @Test func theLastEditOfAPlaceCounts() async throws {
        let connection = recorded(.postgres, catalog(row(0)))
        let session = session(.postgres, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let unnamed = TableRef(name: "orders"), named = TableRef(database: "public", name: "orders")

        let plan = try await CommentPlan.read([edit(unnamed, to: "First"), edit(named, to: "Second")], on: session)

        #expect(plan.edits == [CommentEdit(object: named, kind: .table, new: "Second")])
        #expect(plan.statements.map(\.sql) == [#"COMMENT ON TABLE "public"."orders" IS 'Second'"#])
    }

    @Test func whatPostgresRefusesIsSaidBefore() async throws {
        let connection = recorded(.postgres, catalog(row(0, mayComment: false, comment: "Orders"), row(2, isThere: false)))
        let session = session(.postgres, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let elsewhere = TableRef(database: "sales", name: "orders", catalog: "other")

        let plan = try await CommentPlan.read([
            edit(to: "New"), edit(Self.lines, to: "New"), edit(Self.orders, "gone", to: "New"), edit(elsewhere, to: "New"),
        ], on: session)

        #expect(plan.statements.isEmpty)
        #expect(plan.refused.map(\.obstacle) == [.notFound, .notOwner, .notFound, .notFound])
        #expect(plan.refused.first?.edit.object == elsewhere)
    }

    /// An empty property is there, and adding it once more would be refused.
    @Test func sqlServerTellsAnEmptyCommentFromNone() async throws {
        let connection = recorded(.sqlserver, catalog(row(0, comment: ""), row(1), row(2, comment: "Old"), row(3, comment: "")))
        let session = session(.sqlserver, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let plan = try await CommentPlan.read([
            edit(to: "New"), edit(Self.orders, "a", to: "New"), edit(Self.orders, "b", to: nil), edit(Self.orders, "c", to: nil),
        ], on: session)

        #expect(plan.edits.map(\.old) == ["", nil, "Old"])
        let procedures = ["sp_updateextendedproperty", "sp_addextendedproperty", "sp_dropextendedproperty"]
        #expect(plan.statements.count == 3 && zip(plan.statements, procedures).allSatisfy { $0.sql.hasPrefix("EXEC sys.\($1) ") })
    }

    @Test func whatSQLServerRefusesIsSaidBefore() async throws {
        let connection = recorded(.sqlserver, catalog(
            row(0, inMemory: true), row(1, mayComment: false), row(2, isText: false, comment: "2026"),
            row(3, comment: String(repeating: "a", count: 4_000))
        ))
        let session = session(.sqlserver, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let plan = try await CommentPlan.read([
            edit(to: "New"), edit(Self.lines, to: "New"), edit(Self.lines, "a", to: "New"), edit(Self.lines, "b", to: "New"),
            edit(Self.lines, "c", to: String(repeating: "a", count: 3_751)),
        ], on: session)

        #expect(plan.statements.isEmpty)
        #expect(plan.refused.map(\.obstacle) == [
            .tooLong(limit: 7_500, isBytes: true), .memoryOptimized, .missingPrivilege("ALTER ON [sales].[lines]"), .notRead, .cutOff,
        ])
    }

    // MARK: - Running

    @Test func aRunSavesEveryComment() async throws {
        let connection = recorded(.postgres, catalog(row(0, comment: "Old"), row(1)))
        let session = session(.postgres, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let plan = try await CommentPlan.read([edit(to: "New"), edit(Self.orders, "note", to: "Note")], on: session)
        let begun = OSAllocatedUnfairLock<[Int]>(initialState: [])

        let count = try await plan.run(on: session) { step in begun.withLock { $0.append(step) } }

        #expect(count == 2)
        #expect(begun.withLock { $0 } == [0, 1])
        let limit = ["SELECT current_setting('lock_timeout')", "SET LOCAL lock_timeout = '5s'"]
        let expected: [String] = ["BEGIN"] + limit + plan.statements.map(\.sql) + ["COMMIT"]
        let sent = connection.statementsWithoutProbe.filter { !$0.contains("AS may_comment") }
        #expect(sent == expected)
        #expect(plan.outcome(endedBy: nil) == .init(saved: plan.edits, unknown: [], missingRight: nil))
    }

    /// Also when the run fails, and in a transaction that goes on.
    @Test(arguments: [
        (DriverID.mysql, "SET SESSION lock_wait_timeout = 5", "SET SESSION lock_wait_timeout = 50"),
        (.sqlserver, "SET LOCK_TIMEOUT 5000", "SET LOCK_TIMEOUT -1"),
        (.postgres, "SET LOCAL lock_timeout = '5s'", "SET LOCAL lock_timeout = '2s'"),
    ], [true, false])
    func theFormerLimitComesBack(engine: (driver: DriverID, limit: String, former: String), fails: Bool) async throws {
        let refusal = DriverError.queryFailed(message: "refused", code: nil)
        let failing: [RecordedConnection.Reply] = fails
            ? ["COMMENT ON", "ALTER TABLE", "EXEC sys.sp_"].map { .fails($0, with: refusal) } : []
        let recorded: RecordedConnection
        let connection: any DriverConnection
        if engine.driver == .mysql {
            let described = mysql([Self.orders: Self.rules()], failing)
            (recorded, connection) = (described.recorded, described)
        } else {
            // PostgreSQL finds the transaction of the person here.
            let none: [RecordedConnection.Reply] = engine.driver == .postgres
                ? [] : [.noTransactionIsOpen(engine.driver.testDialect.transactions)]
            recorded = RecordedConnection(matching: .contains, replies: none + failing + [catalog(row(0, comment: "Old"))] + RecordedConnection.Reply.lockWaits)
            connection = recorded
            if engine.driver == .postgres { await recorded.reportServerTransactionState(.open) }
        }
        let session = session(engine.driver, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let plan = try await CommentPlan.read([edit(to: "New")], on: session)

        do {
            let count = try await plan.run(on: session)
            #expect(count == 1 && !fails)
        } catch {
            #expect(fails, "\(error)")
        }

        let sent = recorded.statements
        let limit = try #require(sent.firstIndex(of: engine.limit)), comment = try #require(sent.firstIndex(of: plan.statements[0].sql))
        #expect(limit < comment && sent.last == engine.former)
    }

    /// Only the end of the wait is called one: a statement can be stopped for
    /// other reasons.
    @Test(arguments: [("55P03", true), ("57014", false)])
    func aLockOfAnotherSessionIsTold(state: String, isLocked: Bool) async throws {
        var fields = ServerErrorFields()
        fields.code = state
        fields.isStop = true
        let stopped = RecordedConnection.Reply.fails("COMMENT ON", with: DriverError.queryFailed(message: "canceled", code: nil, fields: fields))
        let connection = recorded(.postgres, catalog(row(0)), stopped.once)
        let session = session(.postgres, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let plan = try await CommentPlan.read([edit(to: "New")], on: session)

        let error = await #expect(throws: UndoneApplyError.self) { try await plan.run(on: session) }

        #expect(plan.outcome(endedBy: error) == .init(saved: [], unknown: [], missingRight: nil, isLocked: isLocked))
        // The same plan can run once the other session is done.
        let count = try await plan.run(on: session)
        #expect(count == 1)
    }

    @Test func commentChangedMeanwhileStopsTheRun() async throws {
        let connection = recorded(
            .postgres, catalog(row(0, comment: "Old"), row(1)).once,
            catalog(row(0, comment: "Old"), row(1, comment: "Written by another"))
        )
        let session = session(.postgres, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let plan = try await CommentPlan.read([edit(to: "New"), edit(Self.lines, to: "New")], on: session)

        let error = await #expect(throws: TableChangedError.self) { try await plan.run(on: session) }

        #expect(error?.table == Self.lines)
        #expect(!connection.statements.contains { $0.hasPrefix("COMMENT") })
        #expect(plan.outcome(endedBy: error) == .init(saved: [], unknown: [], missingRight: nil))
    }

    /// One that the wanted edit knows, one that is another, one that it knows
    /// nothing of, and one that is gone. What is refused is not replaced.
    @Test func aCommentThatNobodyHasSeenIsTold() async throws {
        let connection = recorded(.postgres, catalog(
            row(0, comment: "Old"), row(1, comment: "Written by another"), row(2, comment: "Not read"), row(3),
            row(4, mayComment: false, comment: "Theirs")
        ))
        let session = session(.postgres, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        func column(_ name: String?, _ old: String?) -> CommentEdit {
            CommentEdit(object: Self.orders, kind: .table, column: name, old: old, new: "New")
        }

        let plan = try await CommentPlan.read(
            [column(nil, "Old"), column("a", "Old"), column("b", nil), column("c", "Old"), column("d", nil)], on: session
        )

        #expect(plan.edits.count == 4 && plan.refused.count == 1)
        #expect(plan.changed == [column("a", "Written by another"), column("b", "Not read"), column("c", nil)])
    }

    /// `String` takes the two as equal, and the server keeps them apart.
    @Test func twoFormsOfALetterAreTwoTexts() async throws {
        let (one, other) = ("caf\u{e9}", "cafe\u{301}")
        let connection = recorded(.postgres, catalog(row(0, comment: one)).once, catalog(row(0, comment: other)))
        let session = session(.postgres, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let plan = try await CommentPlan.read([edit(to: other)], on: session)

        #expect(plan.statements.count == 1)
        await #expect(throws: TableChangedError.self) { try await plan.run(on: session) }
    }

    @Test func aReadOnlyConnectionStaysAsItIs() async throws {
        let connection = recorded(.postgres, catalog(row(0)))
        let session = session(.postgres, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        session.tightenProtection(by: ConnectionProtection(isReadOnly: true))
        let plan = try await CommentPlan.read([edit(to: "New")], on: session)

        let error = await #expect(throws: (any Error).self) { try await plan.run(on: session) }

        #expect(plan.statements.count == 1 && !connection.statements.contains(plan.statements[0].sql))
        #expect(plan.outcome(endedBy: error) == .init(saved: [], unknown: [], missingRight: nil))
    }

    /// The server rolls back what no COMMIT came for.
    @Test func aConnectionLostOnTheWaySavesNothing() async throws {
        let lost = RecordedConnection.Reply.fails("COMMENT ON COLUMN", with: DriverError.connectionLost("reset by peer"))
        let connection = recorded(.postgres, catalog(row(0), row(1)), lost)
        let session = session(.postgres, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let plan = try await CommentPlan.read([edit(to: "New"), edit(Self.orders, "note", to: "New")], on: session)

        let error = await #expect(throws: UndoneApplyError.self) { try await plan.run(on: session) }

        #expect(plan.outcome(endedBy: error) == .init(saved: [], unknown: [], missingRight: nil))
    }

    /// With no prompter the request is refused, as every one is.
    @Test(arguments: [DriverID.postgres, .sqlserver])
    func productionAsks(driver: DriverID) async throws {
        let connection = recorded(driver, catalog(row(0)))
        let session = session(driver, connection, isProduction: true)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let plan = try await CommentPlan.read([edit(to: "New")], on: session)

        await #expect(throws: DriverError.self) { try await plan.run(on: session) }

        #expect(plan.statements.count == 1 && !connection.statements.contains(plan.statements[0].sql))
    }

    /// The answer to the COMMIT was lost.
    @Test func withoutAnAnswerNothingIsKnown() async throws {
        let connection = recorded(.postgres, catalog(row(0)))
        let session = session(.postgres, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let plan = try await CommentPlan.read([edit(to: "New")], on: session)

        let error = UnconfirmedApplyError(cause: DriverError.notConnected, total: 1)
        #expect(plan.outcome(endedBy: error) == .init(saved: [], unknown: plan.edits, missingRight: nil))
    }

    // MARK: - MySQL and MariaDB

    private static let columns = """
          `id` int NOT NULL AUTO_INCREMENT COMMENT 'Key',
          `at` timestamp NULL DEFAULT NULL ON UPDATE CURRENT_TIMESTAMP,
          `code` varchar(9) CHARACTER SET latin1 COLLATE latin1_bin DEFAULT NULL COMMENT 'Code' /*!80023 INVISIBLE */,
          `twice` int GENERATED ALWAYS AS ((`id` * 2)) STORED NOT NULL,
          `doc` longtext DEFAULT NULL CHECK (json_valid(`doc`))
        """

    private static func rules(comment: String? = "Orders") -> TableRules {
        var rules = TableRules(columns: [
            MySQLIntrospector.column("id", collation: nil, comment: "Key", extra: "auto_increment", expression: nil),
            MySQLIntrospector.column("at", collation: nil, comment: "", extra: "on update CURRENT_TIMESTAMP", expression: nil),
            MySQLIntrospector.column("code", collation: "latin1_bin", comment: "Code", extra: "INVISIBLE", expression: nil),
            MySQLIntrospector.column("twice", collation: nil, comment: "", extra: "STORED GENERATED", expression: "`id` * 2"),
        ])
        rules.comment = comment
        if comment == nil { rules.unknown = ["comment"] }
        return rules
    }

    private func mysql(
        _ rules: [TableRef: TableRules], columns: String = Self.columns, _ replies: RecordedConnection.Reply...
    ) -> DescribedConnection {
        mysql(rules, columns: columns, replies)
    }

    private func mysql(
        _ rules: [TableRef: TableRules], columns: String = Self.columns, _ replies: [RecordedConnection.Reply]
    ) -> DescribedConnection {
        let mode = RecordedConnection.Reply.rows("sql_mode", columns: ["mode"], rows: [[.text("STRICT_TRANS_TABLES")]])
        let recorded = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(DriverID.mysql.testDialect.transactions), mode] + replies + RecordedConnection.Reply.lockWaits
        )
        return DescribedConnection(recorded, DescribedTables(rules, columns: columns))
    }

    @Test func columnsOfATableShareAStatement() async throws {
        let connection = mysql([Self.orders: Self.rules(), Self.lines: Self.rules(comment: "")])
        let session = session(.mysql, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let plan = try await CommentPlan.read([
            edit(Self.orders, "id", to: "It's the key"), edit(to: #"C:\orders"#), edit(Self.lines, to: "Lines"),
            edit(Self.orders, "at", to: "Changed"), edit(Self.orders, "code", to: nil), edit(Self.orders, "twice", to: "Two times"),
            edit(Self.orders, "doc", to: "Document"),
        ], on: session)

        #expect(plan.refused.isEmpty)
        #expect(plan.statements.map(\.sql) == [
            """
            ALTER TABLE `sales`.`orders`
              MODIFY COLUMN `id` int NOT NULL AUTO_INCREMENT COMMENT 'It''s the key',
              MODIFY COLUMN `at` timestamp NULL DEFAULT NULL ON UPDATE CURRENT_TIMESTAMP COMMENT 'Changed',
              MODIFY COLUMN `code` varchar(9) CHARACTER SET latin1 COLLATE latin1_bin DEFAULT NULL /*!80023 INVISIBLE */,
              MODIFY COLUMN `twice` int GENERATED ALWAYS AS ((`id` * 2)) STORED NOT NULL COMMENT 'Two times',
              MODIFY COLUMN `doc` longtext DEFAULT NULL COMMENT 'Document' CHECK (json_valid(`doc`)),
              ALGORITHM=INPLACE
            """,
            #"ALTER TABLE `sales`.`orders` COMMENT = 'C:\\orders'"#,
            "ALTER TABLE `sales`.`lines` COMMENT = 'Lines'",
        ])
        #expect(plan.statements.allSatisfy { $0.risks.contains(.nonTransactional) })
        #expect(plan.edits.map(\.column) == ["id", "at", "code", "twice", "doc", nil, nil])
        #expect(plan.edits.map(\.old) == ["Key", nil, "Code", nil, nil, "Orders", nil])
    }

    /// What MariaDB shows of a `json` column. The type sets the collation, so
    /// a column with another one, or whose text names none, keeps its text.
    @Test func aJSONColumnIsWrittenAsOne() async throws {
        let json = "longtext CHARACTER SET utf8mb4 COLLATE utf8mb4_bin"
        let connection = mysql([Self.orders: Self.rules()], columns: """
              `doc` \(json) NOT NULL CHECK (json_valid(`doc`)),
              `plain` longtext DEFAULT NULL CHECK (json_valid(`plain`)),
              `general` longtext CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci DEFAULT NULL CHECK (json_valid(`general`)),
              `other` \(json) DEFAULT NULL CHECK (json_valid(`doc`)),
              `text` \(json) DEFAULT NULL
            """)
        let session = session(.mysql, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let plan = try await CommentPlan.read(
            ["doc", "plain", "general", "other", "text"].map { edit(Self.orders, $0, to: "New") }, on: session
        )

        #expect(plan.refused.isEmpty)
        #expect(plan.statements.map(\.sql) == ["""
            ALTER TABLE `sales`.`orders`
              MODIFY COLUMN `doc` json NOT NULL COMMENT 'New' CHECK (json_valid(`doc`)),
              MODIFY COLUMN `plain` longtext DEFAULT NULL COMMENT 'New' CHECK (json_valid(`plain`)),
              MODIFY COLUMN `general` longtext CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci DEFAULT NULL COMMENT 'New' CHECK (json_valid(`general`)),
              MODIFY COLUMN `other` \(json) DEFAULT NULL COMMENT 'New' CHECK (json_valid(`doc`)),
              MODIFY COLUMN `text` \(json) DEFAULT NULL COMMENT 'New',
              ALGORITHM=INPLACE
            """])
    }

    /// A table and two of its columns are two statements on MySQL and three
    /// on PostgreSQL.
    @Test(arguments: [(DriverID.mysql, [2, 1]), (.postgres, [1, 1, 1])])
    func everyEditBelongsToOneStatement(driver: DriverID, counts: [Int]) async throws {
        let connection: any DriverConnection = driver == .mysql
            ? mysql([Self.orders: Self.rules()]) : recorded(driver, catalog(row(0), row(1), row(2)))
        let session = session(driver, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let plan = try await CommentPlan.read(
            [edit(Self.orders, "id", to: "New"), edit(to: "New"), edit(Self.orders, "at", to: "New")], on: session
        )

        let carried = plan.statements.indices.map(plan.edits(ofStatement:))
        #expect(carried.map(\.count) == counts)
        #expect(carried.flatMap { $0 } == plan.edits && Set(plan.edits).count == 3)
        for (statement, edits) in zip(plan.statements, carried) {
            #expect(edits.allSatisfy { statement.sql.contains($0.column ?? "orders") }, "\(statement.sql)")
        }
    }

    /// Nothing is asked of the server for these.
    @Test func tooLongIsSaidBeforeTheReview() async throws {
        let connection = mysql([:])
        let session = session(.mysql, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let plan = try await CommentPlan.read([
            edit(to: String(repeating: "é", count: 2_049)), edit(Self.orders, "id", to: String(repeating: "é", count: 1_025)),
            edit(Self.lines, to: "Lines 😀"),
        ], on: session)

        #expect(plan.refused.map(\.obstacle) == [
            .tooLong(limit: 2_048, isBytes: false), .tooLong(limit: 1_024, isBytes: false), .characterNotSupported,
        ])
        #expect(connection.tables.reads == 0 && connection.recorded.statements.allSatisfy { !$0.contains("ALTER") })
    }

    @Test func whatMySQLCannotGiveBackIsRefused() async throws {
        let damaged = TableRef(database: "sales", name: "damaged"), view = TableRef(database: "sales", name: "open")
        var ofView = TableRules(viewText: "select 1")
        ofView.comment = ""
        // The catalog has a comment for this column.
        let other = Self.columns.replacingOccurrences(of: " COMMENT 'Key'", with: "")
        let connection = mysql([Self.orders: Self.rules(), damaged: Self.rules(comment: nil), view: ofView], columns: other)
        let session = session(.mysql, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let plan = try await CommentPlan.read([
            edit(damaged, to: "New"), edit(damaged, "id", to: "New"), edit(view, to: "New"), edit(Self.lines, to: "New"),
            edit(Self.orders, "id", to: "New"), edit(Self.orders, "gone", to: "New"),
        ], on: session)

        #expect(plan.statements.isEmpty)
        #expect(plan.refused.map(\.obstacle) == [.notRead, .notRead, .notForViews, .notFound, .column(.columnUnreadable), .notFound])
    }

    @Test func definitionChangedMeanwhileStopsTheRun() async throws {
        let connection = mysql([Self.orders: Self.rules()])
        let session = session(.mysql, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let plan = try await CommentPlan.read([edit(Self.orders, "id", to: "New")], on: session)
        connection.tables.setColumns(Self.columns.replacingOccurrences(of: "`id` int ", with: "`id` bigint "))

        let error = await #expect(throws: TableChangedError.self) { try await plan.run(on: session) }

        #expect(error?.table == Self.orders)
        #expect(!connection.recorded.statements.contains { $0.contains("ALTER TABLE") })
    }

    /// The first statement is saved by then, and can have taken long.
    @Test func eachStatementIsCheckedForItself() async throws {
        let connection = mysql([Self.orders: Self.rules(), Self.lines: Self.rules()])
        let session = session(.mysql, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let plan = try await CommentPlan.read([edit(Self.orders, "id", to: "New"), edit(Self.lines, "id", to: "New")], on: session)
        let changed = Self.columns.replacingOccurrences(of: "`id` int ", with: "`id` bigint ")

        let error = await #expect(throws: PartialApplyError.self) {
            try await plan.run(on: session) { _ in connection.tables.setColumns(changed) }
        }

        #expect((error?.failedAt.error as? TableChangedError)?.table == Self.lines)
        // The first statement stays, so the text must not deny it.
        #expect(error?.localizedDescription.contains("nothing was applied") == false)
        #expect(plan.outcome(endedBy: error) == .init(saved: [plan.edits[0]], unknown: [], missingRight: nil))
        #expect(connection.recorded.statements.filter { $0.hasPrefix("ALTER TABLE") } == [plan.statements[0].sql])
    }

    @Test func aConnectionLostOnTheWayLeavesOneUnknown() async throws {
        let lost = RecordedConnection.Reply.fails("ALTER TABLE `sales`.`lines`", with: DriverError.connectionLost("reset by peer"))
        let connection = mysql([Self.orders: Self.rules(), Self.lines: Self.rules()], lost)
        let session = session(.mysql, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let plan = try await CommentPlan.read([edit(to: "New"), edit(Self.lines, to: "New"), edit(Self.lines, "id", to: "New")], on: session)

        let error = await #expect(throws: PartialApplyError.self) { try await plan.run(on: session) }

        #expect(plan.statements.count == 3)
        #expect(plan.outcome(endedBy: error) == .init(saved: [plan.edits[0]], unknown: [plan.edits[1]], missingRight: nil))
    }

    @Test(arguments: ["ERROR", "KEEP"])
    func aTableWithItsHistoryIsRefusedWhereTheServerWould(setting: String) async throws {
        var rules = Self.rules()
        rules.options = ["WITH SYSTEM VERSIONING"]
        let connection = mysql([Self.orders: rules], .rows("system_versioning_alter_history", columns: ["setting"], rows: [[.text(setting)]]))
        let session = session(.mysql, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let plan = try await CommentPlan.read([edit(to: "New"), edit(Self.orders, "id", to: "New")], on: session)

        #expect(plan.edits.map(\.column) == (setting == "KEEP" ? [nil, "id"] : [nil]))
        #expect(plan.refused.map(\.obstacle)
            == (setting == "KEEP" ? [] : [.column(.columnHas("system_versioning_alter_history = ERROR"))]))
    }

    /// Only the statement for the columns asks for a change in place.
    @Test(arguments: [(1845, "id", true), (1846, "id", true), (1846, nil, false), (1205, "id", false)] as [(Int32, String?, Bool)])
    func aCopyThatWouldBeNeededIsTold(code: Int32, column: String?, needsCopy: Bool) async throws {
        let refusal = DriverError.queryFailed(message: "ALGORITHM=INPLACE is not supported", code: code)
        let connection = mysql([Self.orders: Self.rules()], .fails("ALTER TABLE", with: refusal))
        let session = session(.mysql, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let plan = try await CommentPlan.read([edit(Self.orders, column, to: "New")], on: session)

        let error = await #expect(throws: UndoneApplyError.self) { try await plan.run(on: session) }

        #expect(plan.outcome(endedBy: error) == .init(saved: [], unknown: [], missingRight: nil, needsCopy: needsCopy))
    }

    /// MySQL has saved the first statement by then.
    @Test func aLaterRefusalSaysWhatWasSaved() async throws {
        var fields = ServerErrorFields()
        fields.isRefusal = true
        let denied = DriverError.queryFailed(message: "ALTER command denied to user", code: 1142, fields: fields)
        let connection = mysql(
            [Self.orders: Self.rules(), Self.lines: Self.rules()], .fails("ALTER TABLE `sales`.`lines`", with: denied)
        )
        let session = session(.mysql, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let plan = try await CommentPlan.read([
            edit(Self.orders, "id", to: "New"), edit(Self.orders, "at", to: "New"), edit(Self.lines, to: "New"),
        ], on: session)

        let error = await #expect(throws: PartialApplyError.self) { try await plan.run(on: session) }

        #expect(plan.outcome(endedBy: error) == .init(
            saved: Array(plan.edits.prefix(2)), unknown: [], missingRight: .missingPrivilege("ALTER ON `sales`.`lines`")
        ))
    }

    /// A lock that keeps only the second statement back is not told as one
    /// that kept everything from being saved.
    @Test(arguments: [true, false])
    func aLockIsToldOnlyWhenNothingWasSaved(isFirst: Bool) async throws {
        var fields = ServerErrorFields()
        fields.isStop = true
        let locked = DriverError.queryFailed(message: "Lock wait timeout exceeded", code: 1205, fields: fields)
        let connection = mysql(
            [Self.orders: Self.rules(), Self.lines: Self.rules()], .fails("ALTER TABLE `sales`.`\(isFirst ? "orders" : "lines")`", with: locked)
        )
        let session = session(.mysql, connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let plan = try await CommentPlan.read([edit(to: "New"), edit(Self.lines, to: "New")], on: session)

        let error = await #expect(throws: (any Error).self) { try await plan.run(on: session) }

        let saved = isFirst ? [] : [plan.edits[0]]
        #expect(plan.outcome(endedBy: error) == .init(saved: saved, unknown: [], missingRight: nil, isLocked: isFirst))
    }
}

/// A recorded connection whose introspector describes tables of MySQL.
private actor DescribedConnection: DriverConnection {
    nonisolated let recorded: RecordedConnection
    nonisolated let tables: DescribedTables

    init(_ recorded: RecordedConnection, _ tables: DescribedTables) { (self.recorded, self.tables) = (recorded, tables) }

    nonisolated var id: UUID { recorded.id }
    nonisolated var introspector: any Introspector { tables }
    nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> { recorded.execute(sql) }
    nonisolated func cancelCurrentQuery() { recorded.cancelCurrentQuery() }
    func setDatabase(_ name: String) async throws { try await recorded.setDatabase(name) }
    func ping() async -> Bool { true }
    func close() async { await recorded.close() }
}

private final class DescribedTables: TableRulesReading, ColumnDefinitionReading {
    private struct State {
        var columns: String
        var reads = 0
    }

    private let rules: [TableRef: TableRules]
    private let state: OSAllocatedUnfairLock<State>

    init(_ rules: [TableRef: TableRules], columns: String) {
        self.rules = rules
        state = OSAllocatedUnfairLock(initialState: State(columns: columns))
    }

    var reads: Int { state.withLock { $0.reads } }
    func setColumns(_ columns: String) { state.withLock { $0.columns = columns } }

    func rulesWithoutKeys(of refs: [TableRef]) async throws -> [TableRef: TableRules] {
        state.withLock { $0.reads += 1 }
        return rules.filter { refs.contains($0.key) }
    }

    func columnDefinitions(of table: TableRef) async throws -> [ColumnDefinition] {
        let sql = "CREATE TABLE `\(table.name)` (\n\(state.withLock { $0.columns })\n) ENGINE=InnoDB"
        return MySQLIntrospector.columnDefinitions(in: sql, mode: "STRICT_TRANS_TABLES", timestampsAreImplicit: false)
    }

    private static let unscripted = DriverError.unsupported("not scripted")
    func databases() async throws -> [DatabaseInfo] { throw Self.unscripted }
    func objects(in database: String?) async throws -> [SchemaObject] { throw Self.unscripted }
    func tableDetail(_ ref: TableRef) async throws -> TableDetail { throw Self.unscripted }
    func tableStats(_ ref: TableRef) async throws -> TableStats { throw Self.unscripted }
    func ddl(of object: SchemaObject) async throws -> String { throw Self.unscripted }
}
