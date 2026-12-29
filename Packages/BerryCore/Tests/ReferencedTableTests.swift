import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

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
    ) async -> (exact: String?, search: String?) {
        let session = await PlanScript(connections: []).session(driver, on: RecordedConnection(replies: []))
        return table.statements(matching: text, current: current, showing: showing, session: session)
    }

    @Test func aKeyIsFoundByItsIndexAndANameByItsText() async throws {
        let table = try Self.table()
        let select = #"SELECT "id", "name" FROM "crm"."people""#, order = #"ORDER BY "id" LIMIT 51"#
        let first = await statements(table, "", current: [.int(7)])
        #expect(first.exact == #"\#(select) WHERE "id" = 7 \#(order)"#)
        #expect(first.search == "\(select) \(order)")
        #expect(await statements(table, "", current: [.null]).exact == nil)
        let number = await statements(table, "12")
        #expect(number.exact == #"\#(select) WHERE "id" = 12 \#(order)"#)
        #expect(number.search?.hasPrefix(#"\#(select) WHERE "name" ILIKE '%12%'"#) == true)
        // PostgreSQL refuses to compare a number with letters.
        #expect(await statements(table, "ann").exact == nil)
        // Nothing that is shown can hold a part of a text.
        #expect(await statements(table, "ann", showing: ["born"]).search == nil)
    }

    @Test func wildcardsAndQuotesAreSearchedAsTheyAre() async throws {
        let search = try #require(await statements(try Self.table(), #"50%_o'x"#).search)
        #expect(search.contains("ILIKE '%50!%!_o''x%' ESCAPE '!'"), "\(search)")
    }

    @Test func aUUIDIsComparedOnlyWithAUUID() async throws {
        let table = try Self.table(keyType: "uuid")
        #expect(await statements(table, "ann").exact == nil)
        #expect(await statements(table, "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11").exact != nil)
    }

    @Test func sqlServerLimitsItsWay() async throws {
        let search = try #require(await statements(try Self.table(keyType: "int"), "", .sqlserver).search)
        #expect(search == "SELECT [id], [name] FROM [crm].[people] ORDER BY [id] OFFSET 0 ROWS FETCH NEXT 51 ROWS ONLY")
    }

    // MARK: Reading

    private func side(_ rows: [[BerryValue]], hold: (@Sendable (String) async -> Void)? = nil) -> RecordedConnection {
        RecordedConnection(
            matching: .contains,
            replies: [.rows(#"= 1 "#, columns: ["id", "name"], rows: rows.filter { $0[0] == .int(1) }), .rows("SELECT", columns: ["id", "name"], rows: rows)],
            hold: hold
        )
    }

    @Test func aPageSaysThatThereIsMoreAndLeavesTheSessionAlone() async throws {
        let main = side([]), other = side((0..<51).map { [.int($0), .text("n\($0)")] })
        let session = await PlanScript(connections: [other]).session(.postgres, on: main)
        let router = sideReads()
        let page = try await Self.table().rows(matching: "1", showing: ["name"], on: session, through: router, timeout: .seconds(600))
        #expect(page.rows.count == 50 && page.hasMore && page.exactCount == 1)
        // The row with the key comes first, and only once.
        #expect(page.rows.map { $0.key[0] }.prefix(3) == [.int(1), .int(0), .int(2)])
        #expect(page.rows[0].shown == [.text("n1")])
        #expect(main.calls.isEmpty)
        #expect(await router.readOnly.unfinishedLeases == 0)
        await router.closeAll()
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
        let router = sideReads()
        await #expect(throws: SideReadTimedOut.self) {
            _ = try await Self.table().rows(matching: "a", showing: ["name"], on: session, through: router, timeout: .milliseconds(20))
        }
        #expect(await router.readOnly.unfinishedLeases == 0)
        await router.closeAll()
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
