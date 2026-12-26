import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// The gentler form of the statements, and what runs around them.
@Suite("Change of a table in use")
struct OnlineSchemaChangeTests {
    private static let detail = TableDetail(
        ref: TableRef(name: "users"),
        columns: [
            ColumnInfo(name: "id", declaredType: "integer", isNullable: false, defaultValue: nil, isPrimaryKey: true),
            ColumnInfo(name: "email", declaredType: "text", isNullable: false, defaultValue: nil, isPrimaryKey: false),
        ],
        indexes: [IndexInfo(name: "idx_email", isUnique: true, columns: ["email"])], foreignKeys: []
    )

    private func alteration(_ driver: DriverID, isOnline: Bool = true, _ edit: (inout TableDesign) -> Void) -> TableAlteration {
        let original = TableDesign(detail: Self.detail)
        var edited = original
        edit(&edited)
        var alteration = TableAlteration(original: original, edited: edited, driver: driver)
        alteration.isOnline = isOnline
        return alteration
    }

    private func addIndex(_ design: inout TableDesign) {
        design.indexes.append(IndexDesign(name: "idx_new", columns: ["id"], isUnique: false))
    }

    private func editEverything(_ design: inout TableDesign) {
        design.columns.append(ColumnDesign(name: "age", type: "integer"))
        design.indexes = [IndexDesign(name: "idx_new", columns: ["id"], isUnique: true)]
        design.foreignKeys = [ForeignKeyDesign(column: "age", referencedTable: "ages", referencedColumn: "id")]
    }

    // MARK: The statements

    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver, .sqlite, .libsql])
    func withoutTheOptionNothingDiffers(driver: DriverID) throws {
        let usual = alteration(driver, isOnline: false) { design in
            design.columns.append(ColumnDesign(name: "age", type: "integer"))
            addIndex(&design)
        }
        let dialect = driver.testDialect
        let emitted = try #require(driver.schemaChangeEmitter).statements(for: usual.plan, dialect: dialect)
        let planned = try usual.plannedStatements(dialect: dialect)
        #expect(planned == emitted && planned.allSatisfy { $0.online == nil })
    }

    @Test(arguments: [DriverID.sqlite, .libsql])
    func aFileHasNoOtherForm(driver: DriverID) throws {
        #expect(OnlineSchemaChange(driver) == nil)
        let online = try alteration(driver, addIndex).statements(dialect: driver.testDialect)
        #expect(try online == alteration(driver, isOnline: false, addIndex).statements(dialect: driver.testDialect))
    }

    @Test func postgresTakesItsOwnForms() throws {
        let planned = try alteration(.postgres, editEverything).plannedStatements(dialect: PostgresDialect())
        let sqls = planned.map(\.sql)
        #expect(sqls.first == "SET lock_timeout = '5s'")
        #expect(sqls.contains(#"DROP INDEX CONCURRENTLY "idx_email""#))
        #expect(sqls.contains(#"CREATE UNIQUE INDEX CONCURRENTLY "idx_new" ON "users" ("id")"#))
        #expect(sqls.contains(#"ALTER TABLE "users" ADD COLUMN "age" integer"#))
        let added = try #require(planned.firstIndex { $0.online == .unvalidated })
        #expect(sqls[added].contains(#"ADD CONSTRAINT "users_age_fkey" FOREIGN KEY"#) && sqls[added].hasSuffix(" NOT VALID"))
        #expect(sqls[added + 1] == #"ALTER TABLE "users" VALIDATE CONSTRAINT "users_age_fkey""#)
    }

    @Test func theOthersAreAskedToRefuse() throws {
        #expect(try alteration(.mysql, addIndex).statements(dialect: MySQLDialect()) == [
            "SET SESSION lock_wait_timeout = 5", "ALTER TABLE `users` ADD INDEX `idx_new` (`id`), LOCK=NONE",
        ])
        #expect(try alteration(.sqlserver, addIndex).statements(dialect: SQLServerDialect()) == [
            "SET LOCK_TIMEOUT 5000", "CREATE INDEX [idx_new] ON [users] ([id]) WITH (ONLINE = ON)",
        ])
        // MySQL takes no LOCK clause where a table only gets another name.
        let renamed = try alteration(.mysql) { $0.name = "people" }.statements(dialect: MySQLDialect())
        #expect(renamed.count == 2 && renamed.last?.contains("LOCK=NONE") == false)
    }

    /// The second statement calls a constraint by its name, so two without one
    /// get names that nothing else has.
    @Test func aConstraintWithoutANameGetsAFreeOne() {
        let table = TableRef(name: "users")
        let statements = ["id > 0", "id < 9"].map { condition in
            PlannedStatement(sql: "x", changes: [.addCheck(table, CheckSpec(condition: condition))])
        }
        let sqls = OnlineSchemaChange.postgres.rewritten(statements, names: ["users_check"], dialect: PostgresDialect()).map(\.sql)
        #expect(sqls.dropFirst() == [
            #"ALTER TABLE "users" ADD CONSTRAINT "users_check1" CHECK (id > 0) NOT VALID"#,
            #"ALTER TABLE "users" VALIDATE CONSTRAINT "users_check1""#,
            #"ALTER TABLE "users" ADD CONSTRAINT "users_check2" CHECK (id < 9) NOT VALID"#,
            #"ALTER TABLE "users" VALIDATE CONSTRAINT "users_check2""#,
        ])
    }

    /// Dropped first and then refused, the key would be gone.
    @Test func whatARefusalWouldLoseIsNotOffered() {
        let table = TableRef(name: "users")
        let gap = PlannedStatement(sql: "x", risks: [.foreignKeyGap], changes: [.renameTable(table, to: "y")])
        #expect(!OnlineSchemaChange.mysql.suits([gap]))
        #expect(OnlineSchemaChange.sqlServer.suits([gap]))
        let check = CheckSpec(name: "c", condition: "id > 0")
        let replaced = PlannedStatement(sql: "x", changes: [.dropCheck(table, check), .addCheck(table, check)])
        let renamed = PlannedStatement(sql: "x", changes: [.renameColumn(table, from: "id", to: "key")])
        #expect(OnlineSchemaChange.postgres.suits([replaced]) && !OnlineSchemaChange.postgres.suits([replaced, renamed]))
        let created = PlannedStatement(sql: "x", changes: [.createTable(table, TableSpec(columns: []))])
        #expect(!OnlineSchemaChange.postgres.suits([created]))
    }

    @Test func theCostIsThatOfTheFormThatRuns() throws {
        let server = SchemaServer(driver: .postgres, version: "17.2")
        let planned = try alteration(.postgres, editEverything).plannedStatements(dialect: PostgresDialect())
        let costs = server.costs(of: planned)
        let requirements = server.requirements(of: planned, dialect: PostgresDialect())
        for (place, statement) in planned.enumerated() {
            switch statement.online {
            case .lockLimit: #expect(costs[place] == nil)
            case .concurrentIndex: #expect(costs[place]?.blocked == .nothing)
            case .unvalidated:
                #expect(costs[place] == StatementCost(blocked: .writes, work: .definition))
                #expect(requirements[place].isEmpty)
            case .validation:
                #expect(costs[place] == StatementCost(blocked: .nothing, work: .readsRows))
                #expect(server.otherTablesWaiting(for: statement).isEmpty)
            case .onlineOrRefused, nil: #expect(costs[place]?.blocked == .everything)
            }
        }
        let unknown = SchemaServer(driver: .postgres, version: nil).costs(of: planned).compactMap { $0 }
        #expect(unknown.allSatisfy { $0 == .unknown })
    }

    /// The lock of the new column lasts until the common COMMIT.
    @Test func anOnlineIndexBehindABlockingStatementBlocksToo() throws {
        let server = SchemaServer(driver: .sqlserver, version: "16.0.4135.4")
        let alone = try alteration(.sqlserver, addIndex).plannedStatements(dialect: SQLServerDialect())
        #expect(server.costs(of: alone).last == StatementCost(blocked: .nothing, work: .readsRows))
        let behind = try alteration(.sqlserver) { design in
            design.columns.append(ColumnDesign(name: "age", type: "int"))
            addIndex(&design)
        }.plannedStatements(dialect: SQLServerDialect())
        #expect(server.costs(of: behind).last == StatementCost(blocked: .everything, work: .readsRows))
    }

    // MARK: The run

    private func apply(_ alteration: TableAlteration, on connection: RecordedConnection) async throws {
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: alteration.driver, name: "recorded"), connection: connection,
            capabilities: Capabilities(transactions: true), dialect: alteration.driver.testDialect, driverDisplayName: "Recorded",
            tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await alteration.apply(on: session)
    }

    private static let limit = RecordedConnection.Reply.rows("current_setting", columns: ["current_setting"], rows: [[.text("2s")]])

    private func postgres(_ replies: [RecordedConnection.Reply]) -> RecordedConnection {
        RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.postgres), Self.limit] + replies, tableDetail: Self.detail
        )
    }

    @Test func theStepsRunOnTheirOwnAndTheLimitGoesBack() async throws {
        let connection = postgres([])
        try await apply(alteration(.postgres, addIndex), on: connection)
        #expect(connection.statementsWithoutProbe == [
            "SELECT current_setting('lock_timeout')", "SET lock_timeout = '5s'",
            #"CREATE INDEX CONCURRENTLY "idx_new" ON "users" ("id")"#, "SET lock_timeout = '2s'",
        ])
    }

    /// Only the limit differs here, so the change is still undone as a whole.
    @Test func withoutSuchAStepTheTransactionStays() async throws {
        let connection = postgres([])
        let added = alteration(.postgres) { $0.columns.append(ColumnDesign(name: "age", type: "integer")) }
        try await apply(added, on: connection)
        let sent = connection.statementsWithoutProbe
        #expect(sent.first == "BEGIN" && sent.suffix(2) == ["COMMIT", "SET lock_timeout = '2s'"])
    }

    @Test func anOpenTransactionStopsItBeforeTheFirstStatement() async throws {
        let connection = postgres([])
        await connection.reportServerTransactionState(.open)
        await #expect(throws: OpenTransactionRefusal.standsAlone) { try await apply(alteration(.postgres, addIndex), on: connection) }
        #expect(connection.statementsWithoutProbe.isEmpty)
    }

    @Test func anIncompleteIndexIsNamedAndNotRemoved() async throws {
        let left = RecordedConnection.Reply.rows("pg_index", columns: ["?column?"], rows: [[.int(1)]])
        let connection = postgres([.fails("CREATE INDEX"), left])
        let error = try await #require(throws: UnfinishedChangeError.self) {
            try await apply(alteration(.postgres, addIndex), on: connection)
        }
        #expect(error.remains == .invalidIndex("idx_new") && error.removal == #"DROP INDEX CONCURRENTLY "idx_new""#)
        #expect(!connection.statementsWithoutProbe.contains { $0.hasPrefix("DROP INDEX") })
        #expect(connection.statementsWithoutProbe.contains("SET lock_timeout = '2s'"))

        // Nothing is left when the wait ended before the build began.
        let clean = postgres([.fails("CREATE INDEX")])
        await #expect(throws: DriverError.self) { try await apply(alteration(.postgres, addIndex), on: clean) }
    }

    @Test func anIndexThatWasToBeReplacedCanBeBroughtBack() async throws {
        let connection = postgres([.fails("CREATE INDEX")])
        let replaced = alteration(.postgres) { $0.indexes = [IndexDesign(name: "idx_email", columns: ["email"], isUnique: false)] }
        let error = try await #require(throws: PartialApplyError.self) { try await apply(replaced, on: connection) }
        #expect(error.applied.count == 1 && error.restoring == [#"CREATE UNIQUE INDEX "idx_email" ON "users" ("email")"#])
    }

    @Test func aConstraintThatARowBreaksStaysUnchecked() async throws {
        let connection = postgres([.fails("VALIDATE CONSTRAINT")])
        let added = alteration(.postgres) { design in
            design.foreignKeys = [ForeignKeyDesign(column: "id", referencedTable: "ages", referencedColumn: "id")]
        }
        let error = try await #require(throws: UnfinishedChangeError.self) { try await apply(added, on: connection) }
        #expect(error.remains == .uncheckedConstraint("users_id_fkey") && error.removal == #"ALTER TABLE "users" DROP CONSTRAINT "users_id_fkey""#)
        #expect((error.cause as? PartialApplyError)?.applied.count == 1)
    }
}
