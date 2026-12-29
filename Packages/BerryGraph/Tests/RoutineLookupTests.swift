import BerryDriverKit
import Testing

@testable import BerryGraph

/// One function, procedure or trigger as the server tells it now.
@Suite("Reading a single routine")
struct RoutineLookupTests {
    typealias Merge = RoutineMergeTests

    private static func object(_ name: String, _ kind: SchemaObjectKind = .procedure, in database: String? = "dbo") -> SchemaObject {
        SchemaObject(kind: kind, name: name, database: database, catalog: "shop")
    }

    private static let tables = ["orders", "audit_log"].map { object($0, .table) }

    private func read(
        _ object: SchemaObject, on server: any Introspector, driver: DriverID = .sqlserver, among names: [SchemaObject] = tables
    ) async throws -> [RoutineInfo] {
        try await RoutineCatalog.routines(of: object, on: server, driver: driver, database: "shop", among: names)
    }

    @Test func onlyTheTextsOfThatNameAreAskedFor() async throws {
        let server = ScriptedReferences(), id = Merge.routine("p"), other = Merge.routine("other")
        server.put(id, "CREATE PROCEDURE dbo.p AS\nDELETE FROM dbo.orders;\nEXEC dbo.other;")
        server.put(other, "CREATE PROCEDURE dbo.other AS SELECT 1")
        let found = try await read(Self.object("p"), on: server)
        let routine = try #require(found.first)
        #expect(found.map(\.id) == [id])
        #expect(server.askedTexts == [id])
        #expect(server.calls.filter { $0.name == "details" }.flatMap(\.routines) == [id])
        let expected: Set<RoutineUse> = [Merge.text(Merge.orders, .writes), Merge.text(.routine(other), .calls)]
        #expect(expected.isSubset(of: routine.uses.uses))
        #expect(routine.uses.isReadInFull && routine.callers.isEmpty)
    }

    /// A person who may read the routine sees the account. The text and the
    /// settings have no password for anybody.
    @Test func theAccountIsShownAndASecretIsNot() async throws {
        let server = ScriptedRoutines(), id = Merge.routine("p")
        let facts = RoutineFacts(runsAs: .owner("billing_owner"), settings: ["app.api_key=txt-7Kq9"], events: [])
        server.put(id, "CREATE PROCEDURE dbo.p AS\nDECLARE @password varchar(20) = 'txt-7Kq9';\nSELECT 1", facts: facts)
        let routine = try #require(try await read(Self.object("p"), on: server).first)
        #expect(routine.entry.facts.runsAs == .owner("billing_owner"))
        let text = try #require(routine.text?.text)
        #expect(!text.contains("7Kq9") && !routine.entry.facts.settings.joined().contains("7Kq9"))
    }

    @Test func twoTriggersOfOneNameAreTwo() async throws {
        let server = ScriptedRoutines()
        let ids = ["orders", "audit_log"].map { RoutineID(kind: .trigger, name: "log", database: "dbo", table: TableRef(database: "dbo", name: $0)) }
        for id in ids { server.put(id, "CREATE TRIGGER log AFTER INSERT ON \(id.table?.name ?? "") FOR EACH ROW EXECUTE FUNCTION dbo.f()") }
        let found = try await read(Self.object("log", .trigger), on: server, driver: .postgres)
        #expect(found.map(\.id) == ids)
    }

    @Test func anAggregateIsListedAsAFunction() {
        let object = Self.object("total(integer)", .function)
        #expect(RoutineID(kind: .aggregate, name: "total(integer)", database: "dbo").isListed(as: object))
        #expect(!RoutineID(kind: .procedure, name: "total(integer)", database: "dbo").isListed(as: object))
        #expect(!RoutineID(kind: .function, name: "total(integer)", database: "app").isListed(as: object))
        #expect(!RoutineID(kind: .function, name: "total(integer)", database: "dbo").isListed(as: Self.object("total(integer)", .table)))
    }

    /// PostgreSQL lists none of these, and finds one by its name.
    @Test func aMemberOfAnExtensionSaysSo() async throws {
        let server = ScriptedRoutines(), id = Merge.routine("digest(text, text)", .function)
        server.texts[id] = RoutineText(form: .statement, gap: .partOfExtension("pgcrypto"))
        let found = try await read(Self.object("digest(text, text)", .function), on: server, driver: .postgres)
        #expect(found.map(\.id) == [id])
        #expect(found.first?.uses.gaps == [.partOfExtension("pgcrypto")])
    }

    @Test func whatTheServerDoesNotListIsEmpty() async throws {
        let server = ScriptedRoutines()
        #expect(try await read(Self.object("gone"), on: server).isEmpty)
        #expect(try await read(Self.object("gone", .function), on: server, driver: .postgres).isEmpty)
        server.put(Merge.routine("p"), "CREATE PROCEDURE dbo.p AS SELECT 1")
        server.texts = [:]
        #expect(try await read(Self.object("p"), on: server).isEmpty)
        #expect(try await read(Self.object("orders", .table), on: server).isEmpty)
    }

    /// The page can ask on the connection of the person's statements, where it
    /// can be the person who stopped one.
    @Test func aStopEndsTheReading() async throws {
        let server = ScriptedReferences()
        server.put(Merge.routine("p"), "CREATE PROCEDURE dbo.p AS SELECT 1")
        server.namedError = DriverError.cancelled
        await #expect(throws: DriverError.self) { _ = try await read(Self.object("p"), on: server, driver: .postgres) }
    }

    /// Nobody asks for this page again, so a limit that is set on the server is
    /// an error and not something that still comes.
    @Test func aLimitOfTheServerIsAnErrorWithItsCode() async throws {
        let server = ScriptedRoutines()
        server.put(Merge.routine("p"), "CREATE PROCEDURE dbo.p AS SELECT 1")
        server.textError = ServerRefusal.late()
        #expect(try await read(Self.object("p"), on: server, driver: .postgres).map(\.text?.gap) == [.failed(code: "57014")])
    }

    /// The reason stands in place of what it uses, and is no failure.
    @Test func aRefusalIsAReason() async throws {
        let server = ScriptedReferences()
        server.put(Merge.routine("p"), RoutineText(form: .statement, gap: .missingRight("VIEW DEFINITION")))
        server.namedError = ServerRefusal.right()
        server.detailError = ServerRefusal.right()
        let routine = try #require(try await read(Self.object("p"), on: server).first)
        #expect(routine.uses.uses.isEmpty)
        #expect(routine.uses.gaps.contains(.missingRight("VIEW DEFINITION")))
    }
}
