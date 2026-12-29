import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing
import os

@testable import BerryCore

@Suite("Rows a foreign key can refer to", .timeLimit(.minutes(10)))
struct ReferencedTableTests {
    private typealias Pair = ForeignKeyConstraint.Pair

    private static func column(_ name: String, _ type: String) -> ColumnInfo {
        ColumnInfo(name: name, declaredType: type, isNullable: true, defaultValue: nil, isPrimaryKey: false)
    }

    private static func key(_ name: String, _ pairs: [(String, String?)], to target: TableRef) -> ForeignKeyConstraint {
        ForeignKeyConstraint(
            source: TableRef(database: "shop", name: "orders"), target: target, name: name, ordinal: 0,
            pairs: pairs.map { Pair(column: $0.0, referencedColumn: $0.1) }, isEnforced: true, isValidated: true
        )
    }

    private static let people = TableRef(database: "crm", name: "people")

    private static func table(
        _ pairs: [(String, String?)] = [("customer_id", "id")], by column: String = "customer_id", keyType: String = "bigint",
        others: [ColumnInfo] = [column("name", "text"), column("born", "date")]
    ) throws -> ReferencedTable {
        let keys = pairs.compactMap(\.1).map { Self.column($0, keyType) }
        let detail = TableDetail(ref: people, columns: keys + others, indexes: [], foreignKeys: [])
        return try #require(ReferencedTable(key("fk", pairs, to: people), by: column, detail: detail))
    }

    private func sideReads() -> PlanRouter {
        PlanRouter(
            readOnly: ReadOnlyConnections(purpose: .plan, driverType: { _ in PlanScriptedDriver.self }, clock: ManualTime().clock),
            plain: PlanConnections(driverType: { _ in PlanScriptedDriver.self })
        )
    }

    // MARK: The key and the columns

    @Test func theSmallestKeyOfAColumnFillsIt() {
        let both = Self.key("both", [("tenant", "tenant"), ("customer_id", "id")], to: Self.people)
        let tenant = Self.key("tenant", [("tenant", "id")], to: TableRef(database: "crm", name: "tenants"))
        #expect(ReferencedTable.key(of: "TENANT", in: [both, tenant]) == tenant)
        #expect(ReferencedTable.key(of: "customer_id", in: [both, tenant]) == both)
        #expect(ReferencedTable.key(of: "note", in: [both, tenant]) == nil)
        let hidden = Self.key("hidden", [("customer_id", nil)], to: ForeignKeyConstraint.unknownTarget)
        #expect(ReferencedTable.key(of: "customer_id", in: [hidden]) == nil)
        let cut = ForeignKeyConstraint(
            source: both.source, target: both.target, name: "cut", ordinal: 0, pairs: tenant.pairs, isWhole: false,
            isEnforced: true, isValidated: nil
        )
        #expect(ReferencedTable.key(of: "tenant", in: [both, cut]) == both)
    }

    @Test(arguments: [
        (["note", "last_name", "first_name", "name"], ["name", "last_name", "first_name"]),
        (["street", "email"], ["email"]), (["street", "town"], ["street"]), ([], []),
    ] as [([String], [String])])
    func theColumnsPeopleNameARowByAreProposed(texts: [String], proposed: [String]) {
        #expect(ReferencedTable.proposal(from: texts) == proposed)
    }

    @Test func aBinaryColumnIsNotShown() throws {
        let table = try Self.table(others: [Self.column("photo", "bytea"), Self.column("mood", "mood"), Self.column("title", "varchar(20)")])
        #expect(table.columns == ["mood", "title"])
        #expect(table.proposed == ["title"])
    }

    // MARK: Statements

    private func statements(
        _ table: ReferencedTable, _ text: String, current: [BerryValue] = [], showing: [String] = ["name"], _ driver: DriverID = .postgres
    ) async -> (exact: ReadingStatement?, search: ReadingStatement?, byColumn: [ReadingStatement]) {
        let session = await PlanScript(connections: []).session(driver, on: RecordedConnection(replies: []))
        return table.statements(matching: text, current: current, showing: showing, session: session)
    }

    @Test func theKeyChooserSendsTheSameStatements() async throws {
        let table = try Self.table()
        let select = #"SELECT "id", "name" FROM "crm"."people""#, order = #"ORDER BY "id" LIMIT 51"#
        let first = await statements(table, "", current: [.int(7)])
        #expect(first.exact?.sql == #"\#(select) WHERE "id" = $1 \#(order)"#)
        #expect(first.exact?.parameters == [.int(7)])
        #expect(first.search?.sql == "\(select) \(order)")
        #expect(first.search?.parameters == [])
        #expect(await statements(table, "", current: [.null]).exact == nil)
        let number = await statements(table, "12")
        #expect(number.exact?.sql == #"\#(select) WHERE "id" = $1 \#(order)"#)
        #expect(number.exact?.parameters == [.int(12)])
        #expect(number.search?.sql == #"\#(select) WHERE "name" ILIKE $1 ESCAPE '!' \#(order)"#)
        #expect(number.search?.parameters == [.text("%12%")])
        // PostgreSQL refuses to compare a number with letters.
        #expect(await statements(table, "ann").exact == nil)
        // Nothing that is shown can hold a part of a text.
        #expect(await statements(table, "ann", showing: ["born"]).search == nil)
    }

    /// The values of the row that the cell refers to now. A date is written as
    /// the dialect writes it.
    @Test func aKeyOfSeveralColumnsIsFoundByAllOfThem() async throws {
        let table = try Self.table([("customer_id", "id"), ("since", "born")], others: [Self.column("name", "text")])
        let day = BerryValue.date(DateComponents(year: 2024, month: 2, day: 29))
        let exact = try #require(await statements(table, "", current: [.int(7), day]).exact)
        #expect(exact.sql.contains(#"WHERE "born" = '2024-02-29' AND "id" = $1 ORDER BY "id", "born" LIMIT 51"#), "\(exact.sql)")
        #expect(exact.parameters == [.int(7)])
    }

    @Test func aUUIDIsComparedOnlyWithAUUID() async throws {
        let table = try Self.table(keyType: "uuid")
        #expect(await statements(table, "ann").exact == nil)
        #expect(await statements(table, "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11").exact != nil)
    }

    @Test func sqlServerLimitsItsWay() async throws {
        let search = try #require(await statements(try Self.table(keyType: "int"), "", .sqlserver).search)
        #expect(search.sql == "SELECT [id], [name] FROM [crm].[people] ORDER BY [id] OFFSET 0 ROWS FETCH NEXT 51 ROWS ONLY")
    }

    // MARK: Reading

    private func side(_ rows: [[BerryValue]], hold: (@Sendable (String) async -> Void)? = nil) -> RecordedConnection {
        RecordedConnection(
            matching: .contains,
            replies: [.rows(#""id" = $1 "#, columns: ["id", "name"], rows: rows.filter { $0[0] == .int(1) }), .rows("SELECT", columns: ["id", "name"], rows: rows)],
            hold: hold
        )
    }

    /// The chooser with a reading connection from the script of the session.
    private func chooser(_ pool: PlanConnections) throws -> ReferencedTable {
        var table = try Self.table()
        table.readingLane = .init(connections: pool, turns: ServerTurns())
        return table
    }

    private func readings() -> PlanConnections { PlanConnections(purpose: .reading, driverType: { _ in PlanScriptedDriver.self }) }

    @Test func aPageSaysThatThereIsMoreAndLeavesTheSessionAlone() async throws {
        let rows: [[BerryValue]] = (0..<51).map { [.int($0), .text("n\($0)")] }
        // The key is looked for on the first, and the text on the second.
        let main = side([]), sides = [side(rows), side(rows)]
        let session = await PlanScript(connections: sides).session(.postgres, on: main)
        let router = sideReads(), pool = readings()
        let page = try await chooser(pool).rows(matching: "1", showing: ["name"], on: session, through: router, timeout: .seconds(600))
        #expect(page.rows.count == 50 && page.hasMore && page.exactCount == 1)
        // The row with the key comes first, and only once.
        #expect(page.rows.map { $0.key[0] }.prefix(3) == [.int(1), .int(0), .int(2)])
        #expect(page.rows[0].shown == [.text("n1")])
        #expect(main.calls.isEmpty)
        #expect(sides.map { $0.statements.filter { $0.contains("FROM") }.count } == [1, 1])
        #expect(await router.readOnly.unfinishedLeases == 0)
        await router.closeAll()
        await pool.closeAll()
    }

    /// Someone else has the turn on the server for as long as it is held.
    @Test func theRowOfAKeyWaitsForNoOtherSearch() async throws {
        let quick = side([[.int(1), .text("one")]]), slow = side([[.int(1), .text("one")], [.int(21), .text("n1")]])
        let session = await PlanScript(connections: [quick, slow]).session(.postgres, on: side([]))
        let router = sideReads(), pool = readings(), turns = ServerTurns(), held = HeldStatement()
        let other = Task { try await turns.take(on: ServerPlace(session)) { await held.hold("") } }
        try await until { await turns.serversInUse == 1 }
        var table = try Self.table()
        table.readingLane = .init(connections: pool, turns: turns)
        let given = OSAllocatedUnfairLock<[ReferencedTable.Page]>(initialState: [])
        let waits = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let searching = Task { [table] in
            try await table.rows(
                matching: "1", showing: ["name"], on: session, through: router, timeout: .seconds(600),
                onKeyFound: { page in given.withLock { $0.append(page) } }, onWait: { isWaiting in waits.withLock { $0.append(isWaiting) } }
            )
        }
        try await until { waits.withLock { $0 } == [true] }
        let one = ReferencedTable.Row(key: [.int(1)], shown: [.text("one")])
        #expect(given.withLock { $0 } == [ReferencedTable.Page(rows: [one], exactCount: 1)])
        #expect(slow.statements.filter { $0.contains("FROM") }.isEmpty)

        held.release()
        _ = try await other.value
        let page = try await within { try await searching.value }
        #expect(page.rows.map { $0.key[0] } == [.int(1), .int(21)] && page.exactCount == 1)
        #expect(waits.withLock { $0 } == [true, false])
        #expect(given.withLock { $0.count } == 1)
        await router.closeAll()
        await pool.closeAll()
    }

    /// The server takes one connection beside the session's and no other.
    @Test func theRowOfAKeyIsGivenWithoutASecondConnection() async throws {
        let session = await PlanScript(connections: [side([[.int(1), .text("one")]])]).session(.postgres, on: side([]))
        let router = sideReads(), pool = readings()
        let given = OSAllocatedUnfairLock<[ReferencedTable.Page]>(initialState: [])
        await #expect(throws: SidePlanRefused.noConnection) {
            _ = try await self.chooser(pool).rows(
                matching: "1", showing: ["name"], on: session, through: router, timeout: .seconds(600),
                onKeyFound: { page in given.withLock { $0.append(page) } }
            )
        }
        #expect(given.withLock { $0.map(\.exactCount) } == [1])
        await router.closeAll()
        await pool.closeAll()
    }

    /// The first rows need no value, and the current key does.
    @Test func theFirstRowsAreShownWhenTheCurrentKeyCannotBeSent() async throws {
        let quick = side([[.int(1), .text("one")], [.int(2), .text("two")]])
        await quick.reportValueForm(.neither(characterSet: "gbk"))
        let session = await PlanScript(connections: [quick, quick]).session(.postgres, on: side([]))
        let router = sideReads(), pool = readings()
        let page = try await chooser(pool).rows(
            matching: "", current: [.int(2)], showing: ["name"], on: session, through: router, timeout: .seconds(600)
        )
        #expect(page.rows.map { $0.key[0] } == [.int(1), .int(2)] && page.exactCount == 0)
        await router.closeAll()
        await pool.closeAll()
    }

    @Test func aKeyThatCannotBeWrittenIsNotOffered() async throws {
        let unwritable: [BerryValue] = [.unknown(raw: Data([1]), typeName: "x"), .text("a")]
        let others: [[BerryValue]] = (2...51).map { [.int($0), .text("b")] }
        let other = side([unwritable] + others)
        let session = await PlanScript(connections: [other]).session(.postgres, on: side([]))
        let router = sideReads()
        let page = try await Self.table().rows(matching: "", showing: ["name"], on: session, through: router, timeout: .seconds(600))
        #expect(page.rows.map { $0.key[0] } == others.map { $0[0] })
        #expect(page.hasMore)
        await router.closeAll()
    }

    /// The server is held until the search is stopped, however long that is.
    @Test func aSearchEndsAtItsTimeLimit() async throws {
        let other = side([], hold: { _ in try? await Task.sleep(for: .seconds(3_600)) })
        let session = await PlanScript(connections: [other]).session(.postgres, on: side([]))
        let router = sideReads(), pool = readings()
        await #expect(throws: SideReadTimedOut.self) {
            _ = try await self.chooser(pool).rows(matching: "a", showing: ["name"], on: session, through: router, timeout: .milliseconds(20))
        }
        await router.closeAll()
        await pool.closeAll()
    }

    @Test func aDatabaseOfTheSessionAloneIsNotSearched() async throws {
        let main = side([])
        let session = await PlanScript(connections: []).session(.sqlite, on: main, filePath: ":memory:")
        await #expect(throws: SidePlanRefused.noConnection) {
            _ = try await Self.table().rows(matching: "", showing: ["name"], on: session, through: self.sideReads())
        }
        #expect(main.calls.isEmpty)
    }
}
