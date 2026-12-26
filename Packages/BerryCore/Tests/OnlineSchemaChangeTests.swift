import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import os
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
        #expect(sqls.contains(#"DROP INDEX CONCURRENTLY "idx_email""#))
        #expect(sqls.contains(#"CREATE UNIQUE INDEX CONCURRENTLY "idx_new" ON "users" ("id")"#))
        // Each statement runs under the limit that is meant for it.
        #expect(planned.first?.online == .noLockLimit && planned.contains { $0.online == .lockLimit })
        var limit: String?
        for statement in planned {
            if statement.online?.isSetting == true {
                #expect(statement.sql != limit)
                limit = statement.sql
            } else if case .concurrentIndex? = statement.online {
                #expect(limit == "SET lock_timeout = '0s'", "\(statement.sql)")
            } else {
                #expect(limit == "SET lock_timeout = '5s'", "\(statement.sql)")
            }
        }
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
        #expect(sqls == [
            "SET lock_timeout = '5s'",
            #"ALTER TABLE "users" ADD CONSTRAINT "users_check1" CHECK (id > 0) NOT VALID"#,
            #"ALTER TABLE "users" VALIDATE CONSTRAINT "users_check1""#,
            #"ALTER TABLE "users" ADD CONSTRAINT "users_check2" CHECK (id < 9) NOT VALID"#,
            #"ALTER TABLE "users" VALIDATE CONSTRAINT "users_check2""#,
        ])
    }

    private static let users = TableRef(name: "users")

    private func isOffered(_ changes: [SchemaChange], _ online: OnlineSchemaChange = .postgres) -> Bool {
        online.suits(changes.map { PlannedStatement(sql: "x", changes: [$0]) }, dialect: PostgresDialect())
    }

    /// Removed first and then refused, it would be gone. What only shares the
    /// table is another matter.
    @Test func whatARefusalWouldLoseIsNotOffered() {
        let users = Self.users
        let email = IndexSpec(name: "i", columns: ["email"], isUnique: true)
        let named = IndexSpec(name: "i", columns: ["id"])
        let wider = IndexSpec(name: "j", columns: ["email", "id"], isUnique: true)
        let key = ForeignKeySpec(constraintName: "k", column: "id", referencedTable: "ages", referencedColumn: "id")
        var cascading = key
        cascading.onDelete = .cascade
        let primary = KeySpec(name: "p", columns: ["id"], isPrimary: true)
        let moved = KeySpec(name: "p2", columns: ["email"], isPrimary: true)
        let positive = CheckSpec(name: "c", condition: "id > 0")
        let small = CheckSpec(name: "d", condition: "id < 9")
        let replaced: [[SchemaChange]] = [
            [.dropIndex(users, email), .createIndex(users, named)], [.dropIndex(users, email), .createIndex(users, wider)],
            [.dropIndex(users, email), .addKey(users, KeySpec(name: "u", columns: ["email"]))],
            [.dropForeignKey(users, key), .addForeignKey(users, cascading)], [.dropKey(users, primary), .addKey(users, moved)],
            [.dropCheck(users, positive), .addCheck(users, small)],
        ]
        for changes in replaced {
            #expect(!isOffered(changes) && !isOffered(changes, .mysql), "\(changes)")
            #expect(isOffered(changes, .sqlServer), "\(changes)")
            // One statement does both or neither.
            #expect(OnlineSchemaChange.mysql.suits([PlannedStatement(sql: "x", changes: changes)], dialect: MySQLDialect()), "\(changes)")
        }
        let other = IndexSpec(name: "j", columns: ["id"])
        #expect(isOffered([.dropIndex(users, email), .createIndex(users, other)]))
        #expect(isOffered([.dropIndex(users, email), .createIndex(TableRef(name: "people"), email)]))
        #expect(isOffered([.dropCheck(users, positive), .createIndex(users, other)]))
        #expect(!isOffered([.createTable(users, TableSpec(columns: []))]))
    }

    /// A new rule whose rows cannot be asked first could stay behind broken.
    @Test func aRuleThatCannotBeLookedAtIsNotOffered() {
        let users = Self.users
        let positive = SchemaChange.addCheck(users, CheckSpec(name: "c", condition: "id > 0"))
        let number = ColumnSpec(name: "id", type: "integer")
        let wide = SchemaChange.alterColumn(users, from: number, to: ColumnSpec(name: "id", type: "bigint"))
        func key(_ match: String? = nil) -> SchemaChange {
            var key = ForeignKeySpec(constraintName: "k", column: "age", referencedTable: "ages", referencedColumn: "id")
            key.match = match
            return .addForeignKey(users, key)
        }
        #expect(isOffered([positive]) && isOffered([key()]) && isOffered([wide]))
        #expect(!isOffered([wide, positive]) && !isOffered([key("FULL")]))
        // Every row holds NULL in the new column, so none can break the key.
        #expect(isOffered([.addColumn(users, ColumnSpec(name: "age", type: "integer")), key()]))
        #expect(!isOffered([.addColumn(users, ColumnSpec(name: "age", type: "integer", defaultValue: "7")), key()]))
        #expect(!isOffered([.addColumn(users, ColumnSpec(name: "age", type: "serial")), key()]))
        // The other engines make a rule in one statement or not at all.
        #expect(isOffered([wide, positive], .mysql) && isOffered([wide, positive], .sqlServer))
    }

    /// The names a table and a column get in the same change hide nothing, nor
    /// does an index that gets another name and other columns at once.
    @Test func aReplacementIsFoundUnderItsNewName() {
        let people = TableRef(name: "people")
        #expect(!isOffered([
            .dropIndex(Self.users, IndexSpec(name: "i", columns: ["email"])), .renameTable(Self.users, to: "people"),
            .renameColumn(people, from: "email", to: "mail"), .createIndex(people, IndexSpec(name: "j", columns: ["mail"])),
        ]))
        let rebuilt = PlannedStatement(
            sql: "x", risks: [.indexRebuild], changes: [.dropIndex(Self.users, IndexSpec(name: "i", columns: ["email"]))]
        )
        let created = PlannedStatement(sql: "x", changes: [.createIndex(Self.users, IndexSpec(name: "j", columns: ["id"]))])
        #expect(!OnlineSchemaChange.postgres.suits([rebuilt, created], dialect: PostgresDialect()))
    }

    @Test func theCostIsThatOfTheFormThatRuns() throws {
        let server = SchemaServer(driver: .postgres, version: "17.2")
        let planned = try alteration(.postgres, editEverything).plannedStatements(dialect: PostgresDialect())
        let costs = server.costs(of: planned)
        let requirements = server.requirements(of: planned, dialect: PostgresDialect())
        for (place, statement) in planned.enumerated() {
            switch statement.online {
            case .lockLimit, .noLockLimit: #expect(costs[place] == nil)
            case .concurrentIndex: #expect(costs[place]?.blocked == .nothing)
            case .unvalidated:
                #expect(costs[place] == StatementCost(blocked: .writes, work: .definition))
                #expect(requirements[place].isEmpty)
            case .validation:
                #expect(costs[place] == StatementCost(blocked: .nothing, work: .readsRows))
                #expect(server.otherTablesWaiting(in: planned)[place].isEmpty)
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

    /// Pointed at the option is only a failure that can come from it.
    @Test func aRefusalOfTheFormIsToldFromOtherFailures() {
        func failed(_ code: Int32?, _ letters: String? = nil, isStop: Bool = false) -> DriverError {
            var fields = ServerErrorFields()
            fields.code = letters
            fields.isStop = isStop
            return .queryFailed(message: "x", code: code, fields: fields)
        }
        let build = PlannedStatement(sql: "x", online: .concurrentIndex(Self.users))
        let asked = PlannedStatement(sql: "x", online: .onlineOrRefused)
        #expect(OnlineSchemaChange.postgres.canBeRefusal(failed(nil, "0A000"), of: build))
        #expect(!OnlineSchemaChange.postgres.canBeRefusal(failed(nil, "23505"), of: build))
        #expect(!OnlineSchemaChange.postgres.canBeRefusal(failed(nil, "0A000"), of: PlannedStatement(sql: "x")))
        for code: Int32 in [1845, 1846] { #expect(OnlineSchemaChange.mysql.canBeRefusal(failed(code), of: asked)) }
        #expect(!OnlineSchemaChange.mysql.canBeRefusal(failed(1062), of: asked))
        #expect(OnlineSchemaChange.sqlServer.canBeRefusal(failed(1712), of: asked))
        #expect(!OnlineSchemaChange.sqlServer.canBeRefusal(failed(1505), of: asked))
        #expect(!OnlineSchemaChange.sqlServer.canBeRefusal(failed(1222, isStop: true), of: asked))
        #expect(!OnlineSchemaChange.sqlServer.canBeRefusal(DriverError.notConnected, of: asked))
        // Also when statements before it stay, or an index is left.
        let partial = PartialApplyError(
            applied: ["y"], failedStatement: "x", notRun: [], total: 2,
            failedAt: StatementFailure(index: 1, line: nil, error: failed(nil, "0A000")), failedMayBeApplied: false
        )
        let left = UnfinishedChangeError(remains: .invalidIndex("i"), removal: "x", cause: partial)
        #expect(OnlineSchemaChange.postgres.canBeRefusal(partial, of: build) && OnlineSchemaChange.postgres.canBeRefusal(left, of: build))
    }

    // MARK: The run

    private func apply(
        _ alteration: TableAlteration, on connection: RecordedConnection, namesFailure: Bool = false,
        opened: (Session) -> Void = { _ in }, onStep: (@Sendable (Int) async -> Void)? = nil
    ) async throws {
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: alteration.driver, name: "recorded"), connection: connection,
            capabilities: Capabilities(transactions: true), dialect: alteration.driver.testDialect, driverDisplayName: "Recorded",
            tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        opened(session)
        try await alteration.apply(on: session, namesFailure: namesFailure, onStep: onStep)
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
            "SELECT current_setting('lock_timeout')", "SET lock_timeout = '0s'",
            #"CREATE INDEX CONCURRENTLY "idx_new" ON "users" ("id")"#, "SET lock_timeout = '2s'",
        ])
    }

    /// Only the limit differs here, so the change is still undone as a whole.
    @Test func withoutSuchAStepTheTransactionStays() async throws {
        let connection = postgres([])
        let added = alteration(.postgres) { $0.columns.append(ColumnDesign(name: "age", type: "integer")) }
        try await apply(added, on: connection)
        let sent = connection.statementsWithoutProbe
        #expect(sent.first == "BEGIN" && sent.last == "COMMIT")
        // Not left on a server connection that a pooler hands on.
        #expect(sent.contains("SET LOCAL lock_timeout = '5s'") && !sent.contains { $0.hasPrefix("SET lock_timeout") })
    }

    /// The user's own transaction goes on with the limit it had.
    @Test func inAnOpenTransactionTheLimitGoesBackToo() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [Self.limit], tableDetail: Self.detail)
        await connection.reportServerTransactionState(.open)
        let added = alteration(.postgres) { $0.columns.append(ColumnDesign(name: "age", type: "integer")) }
        try await apply(added, on: connection)
        let sent = connection.statementsWithoutProbe
        #expect(!sent.contains("COMMIT") && sent.last == "SET LOCAL lock_timeout = '2s'")
    }

    /// What was applied before is counted without the limits between.
    @Test func theLimitsAreNotCounted() async throws {
        let connection = postgres([.fails("ADD COLUMN")])
        let change = alteration(.postgres) { design in
            design.columns.append(ColumnDesign(name: "age", type: "integer"))
            design.indexes = []
        }
        let steps = OSAllocatedUnfairLock<[Int]>(initialState: [])
        let error = try await #require(throws: PartialApplyError.self) {
            try await apply(change, on: connection, onStep: { step in steps.withLock { $0.append(step) } })
        }
        #expect(error.applied.count == 1 && error.total == 2 && error.notRun.isEmpty)
        #expect(error.failedStatement.contains("ADD COLUMN"))
        #expect(steps.withLock { $0 } == [1, 3])
    }

    /// The statement after the limit was not sent, and the one before it ran.
    @Test func aLimitThatFailsKeepsWhatRan() async throws {
        let gone = DriverError.connectionLost("gone")
        let change = alteration(.postgres) { design in
            design.columns.append(ColumnDesign(name: "age", type: "integer"))
            design.indexes = []
        }
        let second = postgres([.fails("SET lock_timeout = '5s'", with: gone)])
        let partial = try await #require(throws: PartialApplyError.self) {
            try await apply(change, on: second, namesFailure: true)
        }
        #expect(partial.applied.count == 1 && partial.failedAt.index == 1 && !partial.failedMayBeApplied)

        let first = postgres([.fails("SET lock_timeout = '0s'", with: gone)])
        let undone = try await #require(throws: UndoneApplyError.self) {
            try await apply(change, on: first, namesFailure: true)
        }
        #expect(undone.failedAt.index == 0 && !undone.failedMayBeApplied)
    }

    /// The error that names the statement hides neither what the server said
    /// nor what the first step left behind.
    @Test func theFirstStepIsLookedAtAlsoWhenItIsNamed() async throws {
        let left = RecordedConnection.Reply.rows("pg_index", columns: ["indisvalid"], rows: [[.bool(false)]])
        var fields = ServerErrorFields()
        fields.code = "0A000"
        let refusal = DriverError.queryFailed(message: "no", code: nil, fields: fields)
        let change = alteration(.postgres, addIndex)
        let error = try await #require(throws: UnfinishedChangeError.self) {
            try await apply(change, on: postgres([.fails("CREATE INDEX", with: refusal), left]), namesFailure: true)
        }
        #expect(error.remains == .invalidIndex("idx_new") && error.cause is UndoneApplyError)
        let statement = try #require(try change.plannedStatements(dialect: PostgresDialect()).last)
        #expect(OnlineSchemaChange.postgres.canBeRefusal(error, of: statement))
    }

    @Test func anOpenTransactionStopsItBeforeTheFirstStatement() async throws {
        let connection = postgres([])
        await connection.reportServerTransactionState(.open)
        await #expect(throws: OpenTransactionRefusal.standsAlone) { try await apply(alteration(.postgres, addIndex), on: connection) }
        #expect(connection.statementsWithoutProbe.isEmpty)
    }

    /// What the server says of an index that is there.
    private func index(isValid: Bool) -> RecordedConnection.Reply {
        .rows("pg_index", columns: ["indisvalid"], rows: [[.bool(isValid)]])
    }

    @Test func anIncompleteIndexIsNamedAndNotRemoved() async throws {
        let left = index(isValid: false)
        let connection = postgres([.fails("CREATE INDEX"), left])
        let error = try await #require(throws: UnfinishedChangeError.self) {
            try await apply(alteration(.postgres, addIndex), on: connection)
        }
        #expect(error.remains == .invalidIndex("idx_new") && error.removal == #"DROP INDEX CONCURRENTLY "idx_new""#)
        #expect(!connection.statementsWithoutProbe.contains { $0.hasPrefix("DROP INDEX") })
        #expect(connection.statementsWithoutProbe.contains("SET lock_timeout = '2s'"))

        // Lost with the connection, the answer is not taken for a no.
        let lost = postgres([.fails("CREATE INDEX", with: DriverError.connectionLost("gone")), .fails("pg_index")])
        let unknown = try await #require(throws: UnfinishedChangeError.self) { try await apply(alteration(.postgres, addIndex), on: lost) }
        #expect(unknown.remains == .possibleIndex("idx_new") && unknown.removal == error.removal)

        // One that somebody else is building is none of ours.
        var taken = ServerErrorFields()
        taken.code = "42P07"
        let exists = DriverError.queryFailed(message: "relation already exists", code: nil, fields: taken)
        let busy = postgres([.fails("CREATE INDEX", with: exists), left])
        await #expect(throws: DriverError.self) { try await apply(alteration(.postgres, addIndex), on: busy) }

        // Nothing is left when the wait ended before the build began.
        let clean = postgres([.fails("CREATE INDEX")])
        await #expect(throws: DriverError.self) { try await apply(alteration(.postgres, addIndex), on: clean) }
    }

    /// What the server has afterwards decides, not that it was stopped.
    @Test func aStopAfterTheIndexWasBuiltOrRemovedSaysSo() async throws {
        let built = postgres([.fails("CREATE INDEX", with: DriverError.cancelled), index(isValid: true)])
        let error = try await #require(throws: UnfinishedChangeError.self) { try await apply(alteration(.postgres, addIndex), on: built) }
        #expect(error.remains == .completedStep(done: 1, total: 1) && error.removal == nil)
        // An index of the name on another table is not the one that was built.
        let look = try #require(built.statementsWithoutProbe.first { $0.contains("pg_index") })
        #expect(look.contains(#"indrelid = to_regclass('"users"')"#) && look.contains("relname = 'idx_new'"))

        let removal = alteration(.postgres) { $0.indexes = [] }
        let removed = postgres([.fails("DROP INDEX", with: DriverError.cancelled)])
        let gone = try await #require(throws: UnfinishedChangeError.self) { try await apply(removal, on: removed) }
        #expect(gone.remains == .completedStep(done: 1, total: 1))

        // Stopped before they did anything.
        let notBuilt = postgres([.fails("CREATE INDEX", with: DriverError.cancelled)])
        await #expect(throws: DriverError.self) { try await apply(alteration(.postgres, addIndex), on: notBuilt) }
        let kept = postgres([.fails("DROP INDEX", with: DriverError.cancelled), index(isValid: true)])
        await #expect(throws: DriverError.self) { try await apply(removal, on: kept) }
    }

    /// The next connection has no limit to put back and gets none, and what it
    /// says of the index can be from a build that the server goes on with.
    @Test(arguments: ["current_setting", "SET lock_timeout = '0s'", "CREATE INDEX"])
    func afterALostConnectionNothingGoesToTheNextOne(last: String) async throws {
        let opened = OSAllocatedUnfairLock<Session?>(initialState: nil)
        let replies: [RecordedConnection.Reply] = [
            .noTransactionIsOpen(.postgres), Self.limit, index(isValid: false), .fails(last, with: DriverError.connectionLost("gone")),
        ]
        let connection = RecordedConnection(
            matching: .contains, replies: replies,
            hold: { sql in
                guard sql.contains(last), let session = opened.withLock({ $0 }) else { return }
                _ = session.suspend()
                session.gate.resume(refusingNext: [])
            },
            tableDetail: Self.detail
        )
        let error = await #expect(throws: (any Error).self) {
            try await apply(alteration(.postgres, addIndex), on: connection, opened: { session in opened.withLock { $0 = session } })
        }
        #expect(connection.statementsWithoutProbe.last?.contains(last) == true)
        let remains = (error as? UnfinishedChangeError)?.remains
        let expected: UnfinishedChangeError.Remains? = last == "CREATE INDEX" ? .possibleIndex("idx_new") : nil
        #expect(remains == expected)
    }

    /// Lost before the statement was sent: an index of that name, complete or
    /// not, is somebody else's.
    @Test func anIndexThatWasNeverSentIsNotNamed() async throws {
        let opened = OSAllocatedUnfairLock<Session?>(initialState: nil)
        let connection = postgres([index(isValid: false)])
        let error = await #expect(throws: (any Error).self) {
            try await apply(
                alteration(.postgres, addIndex), on: connection, opened: { session in opened.withLock { $0 = session } },
                onStep: { _ in
                    guard let session = opened.withLock({ $0 }) else { return }
                    _ = session.suspend()
                    session.gate.resume(refusingNext: [])
                }
            )
        }
        #expect(error != nil && !(error is UnfinishedChangeError))
        guard case .notSent? = error?.ofStatement as? DriverError else { Issue.record("\(String(describing: error))"); return }
        #expect(!connection.statementsWithoutProbe.contains { $0.contains("CREATE INDEX") })
    }

    /// The first step of two adds the constraint, and the rows are checked by
    /// the second.
    @Test func aStopWhileAConstraintIsAddedNamesIt() async throws {
        let added = alteration(.postgres) { design in
            design.foreignKeys = [ForeignKeyDesign(column: "id", referencedTable: "ages", referencedColumn: "id")]
        }
        let there = postgres([.fails("NOT VALID", with: DriverError.cancelled), constraint(isChecked: false)])
        let error = try await #require(throws: UnfinishedChangeError.self) { try await apply(added, on: there) }
        #expect(error.remains == .uncheckedConstraint("users_id_fkey") && error.removal?.contains("DROP CONSTRAINT") == true)

        let gone = DriverError.connectionLost("gone")
        let lost = postgres([.fails("NOT VALID", with: gone), .fails("pg_constraint", with: gone)])
        let unknown = try await #require(throws: UnfinishedChangeError.self) { try await apply(added, on: lost) }
        #expect(unknown.remains == .possibleConstraint("users_id_fkey"))

        let notAdded = postgres([.fails("NOT VALID", with: DriverError.cancelled)])
        await #expect(throws: DriverError.self) { try await apply(added, on: notAdded) }
        // Nothing has to be asked when the server refused it.
        let refused = postgres([.fails("NOT VALID")])
        await #expect(throws: DriverError.self) { try await apply(added, on: refused) }
        #expect(!refused.statementsWithoutProbe.contains { $0.contains("pg_constraint") })
    }

    /// Both steps are done when the check of the rows is.
    @Test func aStopAfterTheRowsWereCheckedSaysSo() async throws {
        let added = alteration(.postgres) { design in
            design.foreignKeys = [ForeignKeyDesign(column: "id", referencedTable: "ages", referencedColumn: "id")]
        }
        let connection = postgres([.fails("VALIDATE CONSTRAINT", with: DriverError.cancelled), constraint(isChecked: true)])
        let error = try await #require(throws: UnfinishedChangeError.self) { try await apply(added, on: connection) }
        #expect(error.remains == .completedStep(done: 2, total: 2) && error.removal == nil)
    }

    /// With the option on too, so that a refusal undoes the removal.
    @Test func anIndexIsReplacedInOneTransaction() async throws {
        let connection = postgres([.fails("CREATE INDEX")])
        let replaced = alteration(.postgres) { $0.indexes = [IndexDesign(name: "idx_email", columns: ["email"], isUnique: false)] }
        await #expect(throws: DriverError.self) { try await apply(replaced, on: connection) }
        let sent = connection.statementsWithoutProbe
        #expect(sent.first == "BEGIN" && sent.last == "ROLLBACK" && !sent.contains { $0.contains("CONCURRENTLY") })
    }

    /// Asked in a transaction that cannot write, before anything is sent that
    /// would stay.
    @Test func aRowThatBreaksAKeyIsFoundFirst() async throws {
        let row = RecordedConnection.Reply.rows("NOT EXISTS", columns: ["found"], rows: [[.int(1)]])
        let connection = postgres([row])
        let added = alteration(.postgres) { design in
            design.foreignKeys = [ForeignKeyDesign(column: "id", referencedTable: "ages", referencedColumn: "id")]
        }
        let error = try await #require(throws: RowsInTheWayError.self) { try await apply(added, on: connection) }
        #expect(error.requirement.rule == .reference(columns: ["id"], table: "ages"))
        let sent = connection.statementsWithoutProbe
        #expect(!sent.contains { $0.contains("ALTER TABLE") })
        let begin = try #require(sent.firstIndex(of: "BEGIN READ ONLY"))
        #expect(sent[begin + 1] == "SET LOCAL statement_timeout = '5s'" && sent[begin + 3] == "ROLLBACK")

        // Without an answer in time the server looks at the rows itself.
        let slow = postgres([.fails("NOT EXISTS", with: DriverError.cancelled)])
        try await apply(added, on: slow)
        #expect(slow.statementsWithoutProbe.contains { $0.contains("VALIDATE CONSTRAINT") })
    }

    /// What the server says of a constraint that has all its rows checked or
    /// not.
    private func constraint(isChecked: Bool) -> RecordedConnection.Reply {
        .rows("pg_constraint", columns: ["convalidated"], rows: [[.bool(isChecked)]])
    }

    /// The row was written after the look.
    @Test func aConstraintThatARowBreaksStaysUnchecked() async throws {
        let connection = postgres([.fails("VALIDATE CONSTRAINT"), constraint(isChecked: false)])
        let added = alteration(.postgres) { design in
            design.foreignKeys = [ForeignKeyDesign(column: "id", referencedTable: "ages", referencedColumn: "id")]
        }
        let error = try await #require(throws: UnfinishedChangeError.self) { try await apply(added, on: connection) }
        #expect(error.remains == .uncheckedConstraint("users_id_fkey") && error.removal == #"ALTER TABLE "users" DROP CONSTRAINT "users_id_fkey""#)
        #expect((error.cause as? PartialApplyError)?.applied.count == 1)
        let look = try #require(connection.statementsWithoutProbe.first { $0.contains("pg_constraint") })
        #expect(look.contains(#"to_regclass('"users"')"#) && look.contains("conname = 'users_id_fkey'"))

        // Lost with the connection, the answer is not taken for a no.
        let gone = DriverError.connectionLost("gone")
        let lost = postgres([.fails("VALIDATE CONSTRAINT", with: gone), .fails("pg_constraint", with: gone)])
        let unknown = try await #require(throws: UnfinishedChangeError.self) { try await apply(added, on: lost) }
        #expect(unknown.remains == .possibleConstraint("users_id_fkey") && unknown.removal == error.removal)
    }

    /// The answer was lost when the rows were checked already, so nothing is offered
    /// for removal.
    @Test func aCheckedConstraintIsNotCalledUnchecked() async throws {
        let connection = postgres([.fails("VALIDATE CONSTRAINT", with: DriverError.connectionLost("gone")), constraint(isChecked: true)])
        let added = alteration(.postgres) { design in
            design.foreignKeys = [ForeignKeyDesign(column: "id", referencedTable: "ages", referencedColumn: "id")]
        }
        let error = try await #require(throws: PartialApplyError.self) { try await apply(added, on: connection) }
        #expect(error.applied.count == 1)
    }

    /// The step before the limit has succeeded, so what is said of the
    /// failure is not about it.
    @Test func aLimitThatFailsIsNotTheFaultOfTheStepBefore() async throws {
        let left = index(isValid: false)
        let connection = postgres([.fails("SET lock_timeout = '5s'"), left])
        let change = alteration(.postgres) { design in
            design.columns.append(ColumnDesign(name: "age", type: "integer"))
            design.indexes = []
        }
        let error = try await #require(throws: PartialApplyError.self) { try await apply(change, on: connection) }
        #expect(error.applied.count == 1 && error.failedStatement.contains("ADD COLUMN"))
        #expect(!connection.statementsWithoutProbe.contains { $0.contains("pg_index") || $0.contains("ADD COLUMN") })
    }
}
