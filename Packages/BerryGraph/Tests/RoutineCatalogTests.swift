import BerryDriverKit
import BerryDriverTestKit
import CryptoKit
import Foundation
import Testing

@testable import BerryGraph
@testable import BerryStore

@Suite("What the routines of a database use")
struct RoutineCatalogTests {
    typealias Merge = RoutineMergeTests

    private static func table(_ name: String) -> TableRef { TableRef(database: "dbo", name: name) }

    private static func part(_ id: RoutineID, _ uses: [RoutineUse], gaps: [RoutineGap] = [], entryGap: RoutineGap? = nil) -> RoutineCatalog.Part {
        RoutineCatalog.Part(
            entry: RoutineEntry(id: id, facts: RoutineFacts(settings: [], events: []), isRebuilt: false, gap: entryGap),
            uses: RoutineUses(uses: uses, gaps: gaps)
        )
    }

    private static func catalog(_ parts: [RoutineCatalog.Part], sources: [ViewSources] = [], listGaps: [RoutineGap] = []) -> RoutineCatalog {
        var views = RoutineViews()
        views.sources = sources
        return RoutineCatalog(parts: parts, views: views, listGaps: listGaps, readAt: Date(timeIntervalSince1970: 1))
    }

    // MARK: Uses of a table

    @Test func eachRoutineStandsWhereMostIsKnown() {
        let both = Merge.routine("both"), only = Merge.routine("only"), name = Merge.routine("name"), other = Merge.routine("other")
        let several = RoutineUse.Target.oneOf([Self.table("orders"), TableRef(database: "app", name: "orders")])
        let found = Self.catalog([
            Self.part(both, [Merge.text(Merge.orders, .writes), Merge.text(Merge.orders, .reads), Merge.text(Merge.orders, .named)]),
            Self.part(only, [Merge.server(Merge.orders, .uses)]),
            Self.part(name, [Merge.text(several, .reads)]),
            Self.part(other, [Merge.text(Merge.items, .reads)]),
        ]).using(Self.table("orders"))

        #expect(found.writes.map(\.id) == [both] && found.reads.map(\.id) == [both])
        #expect(found.uses.map(\.id) == [only])
        #expect(found.named.map(\.id) == [name])
        #expect(found.searched == 4 && found.canBeMissing.isEmpty)
    }

    @Test func anotherCatalogNameIsTheSameTable() {
        let id = Merge.routine("p")
        let catalog = Self.catalog([Self.part(id, [Merge.text(Merge.orders, .reads)])])
        #expect(catalog.using(TableRef(database: "dbo", name: "orders", catalog: "shop")).reads.map(\.id) == [id])
        #expect(catalog.using(TableRef(database: "app", name: "orders")).reads.isEmpty)
    }

    @Test func aUseThroughAViewIsShown() {
        let id = Merge.routine("report")
        let sources = [
            ViewSources(view: Self.table("open_orders"), sources: [Self.table("orders")]),
            ViewSources(view: Self.table("late_orders"), sources: [Self.table("open_orders"), Self.table("late_orders")]),
        ]
        let part = Self.part(id, [Merge.text(.object(Self.table("late_orders")), .reads)], gaps: [.runTimeStatement])
        let found = Self.catalog([part], sources: sources).using(Self.table("orders"))
        #expect(found.reads.isEmpty)
        #expect(found.through.map(\.view.name) == ["late_orders"])
        #expect(found.through.first?.routines.map(\.id) == [id])
        #expect(found.canBeMissing.isEmpty)
    }

    /// Both views read the table, and one of the routines uses it itself too.
    @Test func aUseByTwoViewsStandsAtTheNearest() {
        let direct = Merge.routine("direct"), report = Merge.routine("report")
        let near = Self.table("open_orders"), far = Self.table("late_orders")
        let views = [Merge.text(.object(near), .reads), Merge.text(.object(far), .reads)]
        let found = Self.catalog([
            Self.part(direct, [Merge.text(Merge.orders, .writes)] + views), Self.part(report, views),
        ], sources: [ViewSources(view: far, sources: [near]), ViewSources(view: near, sources: [Self.table("orders")])])
            .using(Self.table("orders"))
        #expect(found.through.map(\.routines.count) == [2, 2])
        #expect(found.throughViewsAlone.map(\.routine.id) == [report])
        #expect(found.throughViewsAlone.map(\.view) == [near])
    }

    /// A page asks for each table that is shown, on the main actor. The limit
    /// is far above what it takes, to find a cost of routines times views.
    @Test func manyRoutinesAndViewsAreLookedUpAtOnce() {
        let parts = (0..<5_000).map { number in
            Self.part(Merge.routine("p\(number)"), (0..<30).map { Merge.text(.object(Self.table("t\(number % 50)_\($0)")), .reads) })
        }
        let sources = (0..<200).map { ViewSources(view: Self.table("v\($0)"), sources: [Self.table("t0_0")]) }
        let users = (0..<200).map { Self.part(Merge.routine("q\($0)"), [Merge.text(.object(Self.table("v\($0)")), .reads)]) }
        let catalog = Self.catalog(parts + users, sources: sources), table = Self.table("t0_0")
        #expect(catalog.using(table).reads.count == 100)
        #expect(catalog.using(table).through.count == 200)
        var found = 0
        let time = ContinuousClock().measure {
            for _ in 0..<100 { found += catalog.using(table).through.count }
        }
        #expect(found == 20_000)
        #expect(time < .seconds(20), "\(time)")
    }

    @Test func aTriggerTellsWhatItsFunctionWrites() {
        let trigger = RoutineID(kind: .trigger, name: "log", database: "dbo", table: Self.table("orders"))
        let function = Merge.routine("log_order()", .function)
        let found = Self.catalog([
            Self.part(trigger, [Merge.server(.routine(function), .calls)]),
            Self.part(function, [Merge.text(Merge.items, .writes), Merge.text(Merge.orders, .writes)]),
        ]).using(Self.table("orders"))
        #expect(found.alsoWrites == [trigger: [Self.table("items")]])
        #expect(found.triggers.map(\.id) == [trigger])
    }

    /// One that names its table stands in one list alone.
    @Test func aTriggerThatUsesItsTableIsListedOnce() {
        let trigger = RoutineID(kind: .trigger, name: "log", database: "dbo", table: Self.table("orders"))
        let found = Self.catalog([Self.part(trigger, [Merge.text(Merge.orders, .writes)])]).using(Self.table("orders"))
        #expect(found.writes.map(\.id) == [trigger] && found.triggers.isEmpty)
        #expect(trigger.isTrigger(of: TableRef(database: "dbo", name: "orders", catalog: "shop")))
        #expect(!trigger.isTrigger(of: Self.table("items")) && !Merge.routine("orders").isTrigger(of: Self.table("orders")))
    }

    /// A routine that only calls one with a gap has none of its own.
    @Test func whatCanHideAUseIsNamed() {
        let hidden = Merge.routine("hidden"), caller = Merge.routine("caller"), waiting = Merge.routine("waiting"), never = Merge.routine("never")
        let catalog = Self.catalog([
            Self.part(hidden, [], gaps: [], entryGap: .encrypted),
            Self.part(caller, [Merge.text(.routine(hidden), .calls)]),
            Self.part(waiting, [], gaps: [.notReadYet]),
            RoutineCatalog.Part(entry: RoutineEntry(id: never, facts: RoutineFacts(settings: [], events: []), isRebuilt: false, gap: .notReadYet)),
        ], listGaps: [.missingRight("VIEW DEFINITION")])
        let found = catalog.using(Self.table("orders"))
        #expect(found.canBeMissing == [hidden, never])
        #expect(found.listGaps == [.missingRight("VIEW DEFINITION")])
        #expect(found.searched == 2)
        #expect(catalog.withoutDetails == [waiting])
        #expect(catalog.notReadInFull == 4)
    }

    /// Its text was read and scanned, and only the text itself is not there.
    @Test func aTextThatIsNotKeptIsNoHole() {
        let catalog = Self.catalog([Self.part(Merge.routine("p"), [Merge.text(Merge.orders, .reads)], entryGap: .notKept)])
        #expect(catalog.notReadInFull == 0)
        #expect(catalog.using(Self.table("orders")).searched == 1)
    }

    @Test func callersAreRoutinesAndViews() {
        let one = Merge.routine("one", .function), two = Merge.routine("two")
        var views = RoutineViews()
        views.calls = [(Self.table("totals"), [one])]
        let catalog = RoutineCatalog(
            parts: [Self.part(one, [Merge.text(.routine(one), .calls)]), Self.part(two, [Merge.text(.routine(one), .calls)])],
            views: views, listGaps: [], readAt: Date(timeIntervalSince1970: 1)
        )
        #expect(catalog.routines[0].callers == [.routine(two), .view(Self.table("totals"))])
        #expect(catalog.routines[1].callers.isEmpty)
    }

    /// Other names can give the same text another meaning.
    @Test func theVersionOfAScanGoesWithTheNames() {
        let orders = SchemaObject(kind: .table, name: "orders", database: "dbo"), items = SchemaObject(kind: .table, name: "items", database: "dbo")
        let id = Merge.routine("p")
        let version = RoutineScan.version(objects: [orders, items], routines: [id], database: "shop")
        #expect(RoutineScan.version(objects: [items, orders], routines: [id], database: "shop") == version)
        #expect(RoutineScan.version(objects: [orders], routines: [id], database: "shop") != version)
        #expect(RoutineScan.version(objects: [orders, items], routines: [], database: "shop") != version)
        #expect(version > 0)
    }

    // MARK: Reading once

    private func read(
        _ server: ScriptedRoutines, details: Bool = true, engine: SchemaSnapshot.Engine = .sqlserver, clock: ManualClock = ManualClock()
    ) async throws -> RoutineCatalog {
        let catalog = SessionCatalog(introspector: server, connection: RecordedConnection(), engine: engine, version: "16"), start = clock.now
        return try await RoutineCatalog.read(
            on: catalog, scope: .allUserSchemas, details: details, uptime: { .seconds(clock.now.timeIntervalSince(start)) }
        ) { _ in }
    }

    @Test func aReadingShowsMaskedTextsAlone() async throws {
        let server = ScriptedReferences()
        let id = Merge.routine("p")
        server.addTable("orders")
        server.put(id, "CREATE PROCEDURE dbo.p AS\nDECLARE @password varchar(20) = 'txt-7Kq9';\nDELETE FROM dbo.orders;")
        let catalog = try await read(server)
        let routine = try #require(catalog.routines.first)
        let text = try #require(routine.text?.text)
        #expect(text.contains("DELETE FROM dbo.orders") && !text.contains("7Kq9"))
        #expect(catalog.using(Self.table("orders")).writes.map(\.id) == [id])
        #expect(routine.uses.isReadInFull)
        #expect(server.calls.last { $0.name == "details" }?.routines == [id])
    }

    @Test func withoutDetailsTheRoutinesAreNotReadInFull() async throws {
        let server = ScriptedReferences()
        server.put(Merge.routine("p"), "CREATE PROCEDURE dbo.p AS SELECT 1")
        let catalog = try await read(server, details: false)
        #expect(!server.names.contains("details"))
        #expect(catalog.withoutDetails == [Merge.routine("p")])
    }

    /// PostgreSQL takes no other statement in a transaction after a refusal.
    @Test func eachQuestionThatCanBeRefusedHasItsOwnScope() async throws {
        let server = ScriptedReferences()
        server.opensScopes = true
        server.put(Merge.routine("p"), "CREATE PROCEDURE dbo.p AS SELECT 1")
        server.namedError = ServerRefusal.right()
        _ = try await read(server)
        let scopes = ["objects", "list", "named", "details", "sources"].map { server.scopes(of: $0).first ?? nil }
        #expect(!scopes.contains(nil))
        #expect(Set(scopes.compactMap { $0 }).count == 5)
        #expect(server.scopes(of: "texts") == [nil])
        #expect(server.endedScopes.filter { !$0 }.count == 1)
    }

    /// The end of the wait for a lock and moved rows both come from another
    /// session.
    @Test(arguments: [Int32(1222), 601])
    func aLockIsAGapAndNoFailure(code: Int32) async throws {
        let server = ScriptedReferences()
        server.put(Merge.routine("p"), "CREATE PROCEDURE dbo.p AS SELECT 1")
        server.namedError = ServerRefusal.lock(code)
        let catalog = try await read(server, details: false)
        #expect(catalog.routines.first?.uses.gaps.contains(.locked) == true)
    }

    /// PostgreSQL and MySQL report the end of the app's own limit in time as
    /// they report a stop.
    @Test(arguments: [SchemaSnapshot.Engine.postgres, .mysql])
    func aSlowStatementDoesNotEndTheReading(engine: SchemaSnapshot.Engine) async throws {
        let server = ScriptedReferences(), slow = Merge.routine("slow"), quick = Merge.routine("quick")
        for id in [slow, quick] { server.put(id, "CREATE PROCEDURE dbo.\(id.name) AS SELECT 1") }
        server.textErrors = [slow: DriverError.cancelled]
        server.namedError = DriverError.cancelled
        server.detailError = DriverError.cancelled
        let routines = try await read(server, engine: engine).routines
        #expect(routines.map(\.text?.gap) == [.notReadYet, nil])
        #expect(routines.filter { $0.uses.gaps.contains(.notReadYet) }.count == 2)
    }

    /// A reading that nobody stores has no limit of its own in time. A request to
    /// a libSQL server takes the whole of it.
    @Test(arguments: [(SchemaSnapshot.Engine.postgres, 15, 18), (.mysql, 15, 18), (.sqlite, 300, 1)] as [(SchemaSnapshot.Engine, TimeInterval, Int)])
    func aServerThatIsLateForAllIsAskedForFiveMinutes(engine: SchemaSnapshot.Engine, seconds: TimeInterval, questions: Int) async throws {
        let server = ScriptedReferences(), clock = ManualClock()
        for number in 0..<501 { server.put(Merge.routine("p\(number)"), "CREATE PROCEDURE dbo.p AS SELECT 1") }
        server.answerLate(after: seconds, by: clock)
        let catalog = try await read(server, engine: engine, clock: clock)
        let parts = RoutineSource.parts(of: server.entries, driver: engine.driver).count
        #expect(parts > 1)
        #expect(server.names.filter { $0 == "texts" }.count == questions)
        // The names and the views have their turn before the second round.
        #expect(server.names.firstIndex(of: "named") == (questions > parts ? 2 + parts : nil))
        #expect(server.names.contains("sources") == (questions > parts))
        #expect(catalog.routines.allSatisfy { $0.text?.gap == .notReadYet && $0.uses.gaps.contains(.notReadYet) })
        #expect(catalog.routines.count == 501)
    }

    /// To find each of them takes several late answers. The texts behind them,
    /// the names and the views are read all the same.
    @Test func twoSlowTextsAmongManyCostNoOther() async throws {
        let server = ScriptedReferences(), slow = [Merge.routine("p100"), Merge.routine("p400")], clock = ManualClock()
        for number in 0..<1_000 { server.put(Merge.routine("p\(number)"), "CREATE PROCEDURE dbo.p AS SELECT 1") }
        for place in server.entries.indices { server.entries[place].textBytes = 40 }
        server.answerLate(for: Set(slow), by: clock)
        let catalog = try await read(server, details: false, engine: .postgres, clock: clock)
        #expect(catalog.routines.filter { $0.text?.text == nil }.map(\.id) == slow)
        #expect(Array(server.names.prefix(6)) == ["objects", "list", "texts", "texts", "named", "sources"])
        #expect(server.calls.filter { $0.name == "texts" }.map(\.routines.count).prefix(3) == [500, 500, 16])
    }

    /// A driver can answer what took long and leave the rest.
    @Test func aSlowAnswerCountsWhenItLeavesARest() async throws {
        let server = ScriptedRoutines(), clock = ManualClock()
        for number in 0..<10 { server.put(Merge.routine("p\(number)"), "CREATE PROCEDURE dbo.p AS SELECT 1") }
        server.mostTexts = 1
        server.onCall = { if $0.name == "texts" { clock.advance(by: 100) } }
        #expect(try await read(server, engine: .mysql, clock: clock).notReadInFull == 7)
        #expect(server.calls.filter { $0.name == "texts" }.map(\.routines.count) == [10, 9, 8])
    }

    @Test func aLatePartIsAskedForInSmallerOnes() {
        #expect(RoutineSource.smallerParts(of: Array(0..<40)).map(\.count) == [16, 16, 8])
        #expect(RoutineSource.smallerParts(of: Array(0..<16)).map(\.count) == [8, 8])
        #expect(RoutineSource.smallerParts(of: [1, 2, 3]) == [[1, 2], [3]])
        #expect(RoutineSource.smallerParts(of: [1]).isEmpty)
    }

    @Test func aTextThatIsTooLongIsNotAskedFor() async throws {
        let server = ScriptedRoutines()
        let long = Merge.routine("long"), short = Merge.routine("short")
        server.put(long, "CREATE PROCEDURE dbo.long AS SELECT 1")
        server.entries[0].textBytes = RoutineSource.longestText + 1
        server.put(short, "CREATE PROCEDURE dbo.short AS SELECT 1")
        let catalog = try await read(server)
        #expect(server.askedTexts == [short])
        #expect(catalog.routines[0].uses.gaps == [.tooLong(bytes: RoutineSource.longestText + 1)])
    }

    /// The driver answers a part, and is asked again for exactly the rest.
    @Test func theRestIsAskedForUntilItIsThere() async throws {
        let server = ScriptedRoutines()
        let ids = (1...5).map { Merge.routine("p\($0)") }
        for id in ids { server.put(id, "CREATE PROCEDURE dbo.\(id.name) AS SELECT 1") }
        server.mostTexts = 2
        let catalog = try await read(server)
        #expect(server.calls.filter { $0.name == "texts" }.map(\.routines.count) == [5, 3, 1])
        #expect(catalog.notReadInFull == 0)
        server.mostTexts = 0
        server.forgetCalls()
        #expect(try await read(server).notReadInFull == 5)
        #expect(server.calls.filter { $0.name == "texts" }.count == 1)
    }

    @Test func partsHoldAFewHundredTextsOrAFewMegabytes() {
        func entry(_ number: Int, bytes: Int?) -> RoutineEntry {
            RoutineEntry(id: Merge.routine("p\(number)"), facts: RoutineFacts(settings: [], events: []), textBytes: bytes, isRebuilt: false)
        }
        #expect(RoutineSource.parts(of: (0..<1_001).map { entry($0, bytes: 2_000) }, driver: .postgres).map(\.count) == [500, 500, 1])
        #expect(RoutineSource.parts(of: (0..<300).map { entry($0, bytes: nil) }, driver: .postgres).map(\.count) == [204, 96])
        #expect(RoutineSource.parts(of: (0..<9).map { entry($0, bytes: 1_048_576) }, driver: .postgres).map(\.count) == [4, 4, 1])
        // One statement for each text.
        #expect(RoutineSource.parts(of: (0..<101).map { entry($0, bytes: nil) }, driver: .mysql).map(\.count) == [50, 50, 1])
        #expect(RoutineSource.parts(of: [], driver: .postgres).isEmpty)
    }
}

@Suite("Stored routines")
struct RoutineReaderTests {
    typealias Merge = RoutineMergeTests
    private let profile = UUID()

    private func day(_ number: Double) -> Date { Date(timeIntervalSince1970: number * 86_400) }

    private func makeStore(driver: DriverID = .sqlserver) throws -> BerryStore {
        let store = try BerryStore(path: ":memory:")
        let connection = ConnectionProfile(id: profile, driverID: driver.rawValue, name: "Shop", host: "db.example", database: "shop")
        try store.save(connection, key: SymmetricKey(size: .bits256))
        try store.updateSchemaGraphState(profileID: profile) { $0.lastCheckedAt = day(0) }
        return store
    }

    private func addObjects(_ names: [(name: String, kind: String)], to store: BerryStore) throws {
        _ = try store.applySchemaListing(
            profileID: profile, objects: names.map { SchemaListedObject(database: "dbo", name: $0.name, kind: $0.kind, fingerprint: nil) },
            relations: nil, now: day(0)
        )
    }

    private func list(_ ids: [RoutineID], gaps: String? = nil, at date: Date, in store: BerryStore) throws {
        let entries = ids.map { (key: RoutineStorage.key($0), mark: String?("1"), maskedFacts: #"{"events":[],"settings":[]}"#, isRebuilt: false) }
        _ = try store.applyRoutineListing(
            profileID: profile, entries: entries, isWhole: true, listGaps: gaps, place: "db.example", scope: nil, now: date
        )
    }

    private func write(_ text: String, of id: RoutineID, mark: String = "1", at date: Date, in store: BerryStore) throws {
        var change: Int64?
        let read = RoutineTextWrite(
            key: RoutineStorage.key(id), mark: mark, maskedFacts: #"{"events":[],"settings":[]}"#, maskedText: text, maskVersion: 1
        )
        try store.applyRoutineTexts(profileID: profile, [read], scope: nil, now: date, changeID: &change)
    }

    private func write(_ uses: RoutineUses, of id: RoutineID, in store: BerryStore) throws {
        let record = try #require(try store.currentRoutines(profileID: profile).first { $0.key == RoutineStorage.key(id) })
        let write = RoutineUsesWrite(
            id: try #require(record.id), uses: try StoredRoutineUses(uses, hasFormerName: false).json(),
            rows: RoutineStorage.rows(of: uses, by: record.key)
        )
        try store.applyRoutineUses(profileID: profile, [write], version: 1)
    }

    @Test func nothingIsKnownBeforeTheFirstReading() throws {
        let reader = RoutineReader(store: try makeStore())
        #expect(try reader.catalog(profileID: profile) == nil)
        #expect(try reader.recordedFrom(profileID: profile) == nil)
        #expect(try reader.text(profileID: profile, of: Merge.routine("p")) == nil)
    }

    @Test func aRoutineWithoutAnAnswerIsNotReadYet() throws {
        let store = try makeStore(), id = Merge.routine("p")
        try list([id], at: day(1), in: store)
        let catalog = try #require(try RoutineReader(store: store).catalog(profileID: profile))
        #expect(catalog.routines.map(\.id) == [id])
        #expect(catalog.routines[0].uses.gaps == [.notReadYet])
        #expect(catalog.readAt == day(1) && catalog.listGaps.isEmpty)
    }

    @Test func aNarrowScopeIsAGapOfTheList() throws {
        let store = try makeStore()
        try store.updateSchemaGraphState(profileID: profile) { $0.selectedSchemas = #"["dbo"]"# }
        try list([Merge.routine("p")], at: day(1), in: store)
        #expect(try RoutineReader(store: store).catalog(profileID: profile)?.listGaps == [.outsideScope([])])
    }

    @Test func versionsCarryTheirTextAndTheirChange() throws {
        let store = try makeStore(), id = Merge.routine("p"), reader = RoutineReader(store: store)
        try list([id], at: day(1), in: store)
        try write("CREATE PROC p AS SELECT 1", of: id, at: day(1), in: store)
        try write("CREATE PROC p AS SELECT 2", of: id, mark: "2", at: day(2), in: store)

        let versions = try reader.versions(profileID: profile, of: id)
        #expect(versions.map(\.text?.text) == ["CREATE PROC p AS SELECT 2", "CREATE PROC p AS SELECT 1"])
        #expect(versions.map(\.removedAt) == [nil, day(2)])
        #expect(versions[1].changeID == nil)
        let change = try #require(versions[0].changeID)
        let changes = try reader.changes(profileID: profile, changeID: change)
        #expect(changes.map(\.kind) == [.changed])
        #expect(changes.first?.before?.id == versions[1].id && changes.first?.after?.id == versions[0].id)
        #expect(try reader.text(profileID: profile, of: id)?.text == "CREATE PROC p AS SELECT 2")
        #expect(try reader.recordedFrom(profileID: profile) == day(1))
    }

    /// What a later reading can still have is no reason, and neither is a
    /// text that is not whole.
    @Test func whyAnotherTextIsNoChangeIsKnown() throws {
        let store = try makeStore(), id = Merge.routine("p"), reader = RoutineReader(store: store)
        #expect(try reader.unrecordedText(profileID: profile, of: id) == nil)
        try list([id], at: day(1), in: store)
        #expect(try reader.unrecordedText(profileID: profile, of: id) == nil)
        let answers: [(text: String?, gap: RoutineGap?, expected: RoutineGap?)] = [
            ("SELECT 1", nil, nil), (nil, .encrypted, .encrypted), (nil, .notGiven, .notGiven), (nil, .locked, nil),
            ("SELECT 1", .notGiven, nil), (nil, .notGiven, .notGiven), ("SELECT 1", .notGiven, nil), ("SELECT 1", nil, nil),
        ]
        for (number, answer) in answers.enumerated() {
            var change: Int64?
            let read = RoutineTextWrite(
                key: RoutineStorage.key(id), mark: "\(number)", maskedFacts: #"{"events":[],"settings":[]}"#, maskedText: answer.text,
                gap: try RoutineStorage.gap(of: RoutineText(text: answer.text, form: .statement, gap: answer.gap)), maskVersion: 1
            )
            try store.applyRoutineTexts(profileID: profile, [read], scope: nil, now: day(Double(number + 1)), changeID: &change)
            // The text of an earlier answer stays, and the reason is told.
            #expect(try reader.text(profileID: profile, of: id) == RoutineText(text: "SELECT 1", form: .statement, gap: answer.gap))
            #expect(try reader.unrecordedText(profileID: profile, of: id) == answer.expected, "answer \(number)")
        }
    }

    @Test func theTextsOfSeveralAreReadTogether() throws {
        let store = try makeStore(), ids = ["one", "two", "without"].map { Merge.routine($0) }
        try list(ids, at: day(1), in: store)
        for id in ids.prefix(2) { try write("CREATE PROC \(id.name) AS SELECT 1", of: id, at: day(1), in: store) }
        try write("CREATE PROC one AS SELECT 2", of: ids[0], mark: "2", at: day(2), in: store)
        let texts = try RoutineReader(store: store).texts(profileID: profile, of: [ids[0], ids[2]])
        #expect(texts == [ids[0]: "CREATE PROC one AS SELECT 2"])
    }

    /// The account can see less than before, or more.
    @Test func onlyAWholeListTellsThatOneIsGoneOrNew() throws {
        let cases: [(gaps: String?, gone: RoutineChange.Kind, new: RoutineChange.Kind)] = [
            (nil, .removed, .added), (#"[{"notSupported":{}}]"#, .noLongerListed, .nowListed),
        ]
        for (gaps, gone, new) in cases {
            let store = try makeStore(), one = Merge.routine("one"), two = Merge.routine("two")
            try list([one], gaps: gaps, at: day(1), in: store)
            try list([two], gaps: gaps, at: day(2), in: store)
            let change = try #require(try store.schemaChanges(profileID: profile, afterID: 0, since: nil, limit: 10).last)
            let changes = try RoutineReader(store: store).changes(profileID: profile, changeID: change.id ?? 0)
            #expect(changes.first { $0.id == one }?.kind == gone)
            #expect(changes.first { $0.id == two }?.kind == new)
        }
    }

    @Test func aChangeOfThousandsIsListedWithoutTexts() throws {
        let store = try makeStore(), one = Merge.routine("one"), two = Merge.routine("two"), reader = RoutineReader(store: store)
        #expect(try reader.recorded(profileID: profile).isEmpty)
        try list([one, two], at: day(1), in: store)
        for id in [one, two] { try write("CREATE PROC \(id.name) AS SELECT 1", of: id, at: day(1), in: store) }
        try store.updateSchemaGraphState(profileID: profile) { $0.lastCheckedAt = day(2) }
        for id in [one, two] { try write("CREATE PROC \(id.name) AS SELECT 2", of: id, mark: "2", at: day(2), in: store) }

        let mark = try #require(try reader.changeMarks(profileID: profile, of: two).first)
        #expect(mark.routineCount == 1 && RoutineReader.listGaps(of: mark).isEmpty)
        let changeID = try #require(mark.id)
        let listed = try reader.changes(profileID: profile, changeID: changeID, withTexts: false)
        #expect(listed.map(\.id) == [one, two])
        #expect(listed.allSatisfy { $0.before != nil && $0.before?.text == nil && $0.after?.text == nil })
        let ofTwo = try reader.changes(profileID: profile, changeID: changeID, of: two, withTexts: false)
        #expect(ofTwo.map(\.id) == [two])
        let ids = try #require(ofTwo.first).versionIDs
        #expect(try reader.texts(ofVersions: ids) == [ids[0]: "CREATE PROC two AS SELECT 1", ids[1]: "CREATE PROC two AS SELECT 2"])
        #expect(try reader.recorded(profileID: profile) == [one, two])
        #expect(try reader.changeMarks(profileID: profile, of: Merge.routine("three")).isEmpty)
    }

    /// A pass that still runs can add to its change.
    @Test func aChangeAfterTheLastCheckIsNotListedYet() throws {
        let store = try makeStore(), id = Merge.routine("p"), reader = RoutineReader(store: store)
        try list([id], at: day(1), in: store)
        try write("a", of: id, at: day(1), in: store)
        try store.updateSchemaGraphState(profileID: profile) { $0.lastCheckedAt = day(2) }
        try write("b", of: id, mark: "2", at: day(2), in: store)
        #expect(try reader.changeMarks(profileID: profile, of: id).count == 1)
        try store.updateSchemaGraphState(profileID: profile) { $0.lastCheckedAt = day(0) }
        #expect(try reader.changeMarks(profileID: profile, of: id).isEmpty)
    }

    @Test func theQueryOfAViewTellsWhatItCalls() throws {
        let store = try makeStore(), id = Merge.routine("total", .function)
        try addObjects([("orders", "table"), ("totals", "view")], to: store)
        _ = try store.applySchemaRules(
            profileID: profile,
            rules: [SchemaRulesRecord(
                database: "dbo", name: "totals", kind: "view",
                rules: try TableRules(viewText: "CREATE VIEW dbo.totals AS SELECT dbo.total(id) AS t FROM dbo.orders").json()
            )], scope: nil
        )
        try list([id], at: day(1), in: store)
        let catalog = try #require(try RoutineReader(store: store).catalog(profileID: profile))
        #expect(catalog.routines[0].callers == [.view(TableRef(database: "dbo", name: "totals"))])
        // SQL Server tells the sources itself, so none are taken from the text.
        #expect(catalog.viewSources.isEmpty && catalog.viewsReadFromText.isEmpty)
    }

    // MARK: The graph

    @Test func theGraphOfTablesIsUnchanged() throws {
        let store = try makeStore(), id = Merge.routine("p"), reader = GraphReader(store: store)
        try addObjects([("orders", "table")], to: store)
        let before = try reader.tableGraph(profileID: profile)
        #expect(try reader.routineGraph(profileID: profile).nodes.keys.sorted() == before.nodes.keys.sorted())

        try list([id], at: day(1), in: store)
        try write("CREATE PROC p AS DELETE FROM dbo.orders", of: id, at: day(1), in: store)
        try write(
            RoutineUses(uses: [
                Merge.server(Merge.orders, .writes), Merge.text(Merge.orders, .writes), Merge.text(Merge.orders, .named),
                Merge.text(.notFound("missing"), .reads),
            ], gaps: []), of: id, in: store
        )

        let after = try reader.tableGraph(profileID: profile)
        #expect(after.nodes.keys.sorted() == before.nodes.keys.sorted())
        #expect(after.edges.count == before.edges.count)
        let graph = try reader.routineGraph(profileID: profile)
        let node = GraphID.node(.procedure, database: "dbo", name: "p"), table = GraphID.node(.table, database: "dbo", name: "orders")
        #expect(graph.nodes[node]?.kind == .procedure)
        let edges = graph.edges.filter { $0.src == node }
        #expect(edges.map(\.dst) == [table])
        #expect(edges.map(\.kind) == [.writes])
        #expect(edges.first?.attrs["basis"] == nil)
    }
}
