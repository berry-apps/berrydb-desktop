import BerryDriverKit
import Foundation
import GRDB
import Testing

@testable import BerryGraph
@testable import BerryStore

@Suite("Named points of a schema")
struct SchemaPointsTests {
    private typealias Object = SchemaSnapshot.Object
    private let profile = UUID()

    private func day(_ number: Double) -> Date { Date(timeIntervalSince1970: number * 86_400) }

    private func make() throws -> (store: BerryStore, points: SchemaPoints) {
        let store = try BerryStore(path: ":memory:")
        try store.save(ConnectionProfile(id: profile, driverID: "postgres", name: "Shop"))
        return (store, SchemaPoints(store: store))
    }

    private func pass(_ objects: [Object], at date: Date, in store: BerryStore) throws {
        try Compared.record(objects, of: profile, at: date, in: store)
    }

    private func orders(_ columns: String..., rules: TableRules = TableRules()) -> Object {
        Compared.table("orders", columns.map { Compared.column($0) }, rules: rules)
    }

    private var notes: Object { Compared.table("notes", [Compared.column("id")]) }
    private var log: Object { Compared.table("log", in: "audit", [Compared.column("id")]) }

    @Test func anEarlierVersionOutlivesItsHistory() throws {
        let (store, points) = try make()
        try pass([orders("id"), notes], at: day(1), in: store)
        try pass([orders("id", "total")], at: day(2), in: store)
        let point = try points.add(try points.recorded(profile, at: day(1)), for: profile, name: "Before", note: "With notes")
        #expect(point.takenAt == day(1) && point.coverage?.objects == 2 && point.coverage?.unread == 0)
        #expect(point.coverage?.database == "shop" && point.coverage?.schemas == ["public"] && point.coverage?.isWhole == true)

        try store.pruneSchemaHistory(profileID: profile, olderThan: day(400), keepingAtMost: 0)
        #expect(throws: RecordedSchemaReader.Refusal.self) { try points.recorded(profile, at: day(1)) }

        let now = try RecordedSchemaReader(store: store).latest(profileID: profile, driver: .postgres)
        let result = try SchemaComparison(source: points.schema(of: point.id), target: now)
        #expect(Dictionary(result.entries.map { ($0.id.name, $0.outcome) }, uniquingKeysWith: { first, _ in first })
            == ["orders": .different, "notes": .onlyInSource])
        #expect(result.isWholeRecord && result.doubts.isEmpty)
    }

    @Test func twoPointsAreCompared() throws {
        let (store, points) = try make()
        try pass([orders("id")], at: day(1), in: store)
        let old = try points.add(try points.recorded(profile, at: day(1)), for: profile, name: "a", note: "")
        let same = try points.add(try points.recorded(profile, at: day(1)), for: profile, name: "a", note: "")
        try pass([orders("id", "total")], at: day(2), in: store)
        let new = try points.add(try points.recorded(profile, at: day(2)), for: profile, name: "b", note: "")
        try store.deleteSchemaGraph(profileID: profile)
        #expect(try points.all(of: profile).map(\.id) == [new.id, same.id, old.id])
        #expect(try SchemaComparison(source: points.schema(of: old.id), target: points.schema(of: same.id)).isClean)
        let result = try SchemaComparison(source: points.schema(of: old.id), target: points.schema(of: new.id))
        #expect(result.entries.map(\.outcome) == [.different])
    }

    /// An earlier version of the app kept points without the comments of
    /// tables. That is no difference to a table that has one.
    @Test func pointBeforeTableCommentsShowsNoDifference() throws {
        let (store, points) = try make()
        let point = try points.add(Compared.snapshot(.postgres, [orders("id"), notes]), for: profile, name: "Before", note: "")
        let copy = try #require(try store.schemaPointCopy(id: point.id))
        #expect(!copy.contains("comment"))
        let old = try points.schema(of: point.id)
        let now = Compared.snapshot(.postgres, [Compared.described(orders("id"), "A"), Compared.described(notes, "")])
        for (source, target, side) in [(old, now, SchemaComparison.Side.source), (now, old, .target)] {
            let result = try SchemaComparison(source: source, target: target)
            #expect(result.entries.map(\.outcome) == [.equal, .equal] && result.isClean)
            #expect(result.sidesWithoutTableComments == [side])
        }
    }

    /// Points and files of an earlier version of the app do not say which
    /// release wrote the query of a view, and those of now do.
    @Test func whoWroteAQueryIsNoDifference() throws {
        let (store, points) = try make()
        func shop(_ release: String?) -> SchemaSnapshot { Compared.snapshot(.postgres, [Compared.view("big", " SELECT id\n   FROM public.t;", release: release)]) }
        let point = try points.add(shop(nil), for: profile, name: "Before", note: "")
        #expect(try #require(try store.schemaPointCopy(id: point.id)).contains("view_release") == false)
        let data = try SchemaFile.data(of: shop(nil))
        for old in [try points.schema(of: point.id), try SchemaFile.snapshot(from: data), shop("14")] {
            for (source, target) in [(old, shop("16")), (shop("16"), old)] {
                let result = try SchemaComparison(source: source, target: target)
                #expect(result.entries.map(\.outcome) == [.equal] && result.isClean)
            }
        }
        #expect(try SchemaFile.snapshot(from: SchemaFile.data(of: shop("16"))).objects.first?.rules?.viewRelease == "16")
    }

    /// The same for the kind of a table.
    @Test func theKindOfATableIsNoDifference() throws {
        let (store, points) = try make()
        func shop(_ kind: TableRules.TableKind?) -> SchemaSnapshot {
            var rules = TableRules()
            rules.tableKind = kind
            return Compared.snapshot(.sqlserver, [Compared.table("orders", in: "dbo", [Compared.column("id", "int")], rules: rules)])
        }
        let point = try points.add(shop(nil), for: profile, name: "Before", note: "")
        #expect(try #require(try store.schemaPointCopy(id: point.id)).contains("table_kind") == false)
        for old in [try points.schema(of: point.id), try SchemaFile.snapshot(from: SchemaFile.data(of: shop(nil)))] {
            for (source, target) in [(old, shop(.ordinary)), (shop(.history), old)] {
                let result = try SchemaComparison(source: source, target: target)
                #expect(result.entries.map(\.outcome) == [.equal] && result.isClean)
            }
        }
        #expect(try SchemaFile.snapshot(from: SchemaFile.data(of: shop(.external))).objects.first?.rules?.tableKind == .external)
    }

    @Test func whatCouldNotBeReadIsSaidAndNotTakenForDropped() throws {
        let (_, points) = try make()
        var hidden = TableRules()
        hidden.unknown = ["indexes"]
        var read = Compared.snapshot(
            .postgres,
            [Compared.table("orders", [], unread: .refused("no")), Compared.table("notes", [Compared.column("id")], rules: hidden)]
        )
        read.limitedTo = ["public"]
        let point = try points.add(read, for: profile, name: "a", note: "", database: "own")
        let coverage = try #require(point.coverage)
        #expect(coverage.schemas == ["public"] && !coverage.isWhole && coverage.objects == 2 && coverage.unread == 2)
        #expect(coverage.database == "own" && coverage.sawEverything == nil)

        let now = Compared.snapshot(.postgres, [orders("id"), notes, log])
        let result = try SchemaComparison(source: points.schema(of: point.id), target: now)
        #expect(result.differences == 0)
        #expect(result.uncovered == [.init(side: .source, schemas: ["audit"])])
        #expect(throws: SchemaFile.Failure.schemasNotCovered(["audit"])) { try points.schema(of: point.id).limited(to: ["audit"]) }
    }

    @Test func anAccountThatMayNotSeeEverythingIsSaid() throws {
        let (_, points) = try make()
        let whole = Compared.snapshot(.mysql, [notes])
        let part = SchemaSnapshot(engine: .mysql, version: "8", readAt: day(1), schemas: ["public"], objects: [notes], facts: nil)
        #expect(try points.add(whole, for: profile, name: "a", note: "").coverage?.sawEverything == true)
        #expect(try points.add(part, for: profile, name: "b", note: "").coverage?.sawEverything == false)
    }

    /// The type of a generated column on SQLite is in no history, so a
    /// recorded version of such a table is as whole as it can be.
    @Test func aFactThatNoHistoryHasIsNoReasonToRefuse() throws {
        let store = try BerryStore(path: ":memory:"), points = SchemaPoints(store: store)
        try store.save(ConnectionProfile(id: profile, driverID: "sqlite", name: "File"))
        var column = TableRules.Column(name: "total")
        column.expression = "price * 2"
        let table = Compared.table("orders", in: nil, [Compared.column("id")], rules: TableRules(columns: [column]))
        try Compared.record([table], of: profile, at: day(1), facts: nil, in: store)
        let point = try points.add(try points.recorded(profile, at: day(1)), for: profile, name: "a", note: "", database: "shop.sqlite")
        #expect(point.coverage?.unread == 0 && point.coverage?.database == "shop.sqlite")
    }

    @Test func theBaselineAndThePointsLeaveEachOtherAlone() throws {
        let (store, points) = try make()
        let baselines = SchemaBaselines(store: store)
        try pass([orders("id")], at: day(1), in: store)
        try baselines.pin(try baselines.recorded(profile, beside: nil), from: .now, for: profile, at: day(1))
        try pass([orders("id", "total")], at: day(2), in: store)
        let baseline = try #require(try baselines.checkRecorded(profile, at: day(2)))
        #expect(baseline.check?.counted == 1)

        let point = try points.add(try points.recorded(profile, at: day(2)), for: profile, name: "a", note: "")
        #expect(try baselines.baseline(of: profile) == baseline)
        #expect(try baselines.drifts(of: profile).count == 1)

        try baselines.pin(try baselines.recorded(profile, beside: nil), from: .now, for: profile, at: day(3))
        try baselines.remove(of: profile, at: day(4))
        #expect(try points.all(of: profile) == [point])
        #expect(try points.schema(of: point.id).objects.map(\.key.name) == ["orders"])
    }

    @Test func aVersionWithoutItsRulesIsRefused() throws {
        let (store, points) = try make()
        try pass([orders("id", rules: TableRules(viewText: "a")), notes], at: day(1), in: store)
        try pass([orders("id"), notes], at: day(2), in: store)
        #expect(try points.recorded(profile, at: day(1)).objects.count == 2)
        #expect(throws: RecordedSchemaReader.Refusal.tooEarly(earliest: day(1))) { try points.recorded(profile, at: day(0)) }
        try store.write { try $0.execute(sql: "DELETE FROM schema_rules_version") }
        #expect(throws: RecordedSchemaReader.Refusal.notAllStored(1)) { try points.recorded(profile, at: day(1)) }
        #expect(try points.all(of: profile).isEmpty)
    }

    @Test func theVersionOfACheckThatStoppedIsRefused() throws {
        let (store, points) = try make()
        #expect(throws: RecordedSchemaReader.Refusal.nothingRecorded) { try points.recorded(profile, at: day(1)) }
        try pass([orders("id")], at: day(1), in: store)
        let listed = SchemaListedObject(database: "public", name: "notes", kind: "table", fingerprint: "v1")
        _ = try store.applySchemaListing(profileID: profile, objects: [listed], relations: [], now: day(2))
        #expect(throws: RecordedSchemaReader.Refusal.checkNotFinished) { try points.recorded(profile, at: day(2)) }
        try pass([notes, log], at: day(3), in: store)
        #expect(throws: RecordedSchemaReader.Refusal.checkNotFinished) { try points.recorded(profile, at: day(2)) }
        #expect(try points.recorded(profile, at: day(3)).objects.count == 2)
    }

    @Test func schemasThatWereLeftOutLaterAreMissed() throws {
        let (store, points) = try make()
        try pass([orders("id"), log], at: day(1), in: store)
        try store.saveSchemaScope(profileID: profile, selectedSchemas: ["public"], now: day(2))
        try pass([orders("id")], at: day(3), in: store)
        #expect(throws: RecordedSchemaReader.Refusal.schemasDeleted) { try points.recorded(profile, at: day(1)) }
        // More schemas later take nothing from the version before.
        try store.saveSchemaScope(profileID: profile, selectedSchemas: ["public", "audit"], now: day(4))
        try pass([orders("id"), log], at: day(5), in: store)
        let point = try points.add(try points.recorded(profile, at: day(3)), for: profile, name: "a", note: "")
        #expect(point.coverage?.schemas == ["public"] && point.coverage?.isWhole == false)
    }

    /// The history can lack the rules of a table that was listed all the same.
    @Test func aPointCountsWhatItsHistoryDidNotRecord() throws {
        let (_, points) = try make()
        var objects = [orders("id"), notes]
        objects[0].unrecorded = ["constraints", "indexes"]
        objects[1].unrecorded = ["generated_type"]
        let point = try points.add(Compared.snapshot(.postgres, objects), for: profile, name: "a", note: "")
        #expect(point.coverage?.unread == 1)
    }

    @Test func nothingIsKeptOfWhatIsRefused() throws {
        let (store, points) = try make()
        #expect(throws: SchemaPoints.Refusal.empty) {
            try points.add(Compared.snapshot(.postgres, []), for: profile, name: "a", note: "")
        }
        #expect(throws: SchemaPointsFull.self) {
            try points.add(Compared.snapshot(.postgres, [notes]), for: profile, name: "a", note: "", limit: 10)
        }
        #expect(throws: SchemaBaselines.Refusal.notSaved) { try points.recorded(UUID(), at: day(1)) }
        #expect(try points.all(of: profile).isEmpty)

        let point = try points.add(Compared.snapshot(.postgres, [notes]), for: profile, name: "a", note: "")
        try points.change(point.id, name: "b", note: "c")
        #expect(try points.all(of: profile).map { [$0.name, $0.note] } == [["b", "c"]])
        try points.delete(point.id)
        #expect(throws: SchemaPoints.Refusal.deleted) { try points.change(point.id, name: "b", note: "") }
        #expect(throws: SchemaPoints.Refusal.deleted) { try points.schema(of: point.id) }

        // Written by another version of the app: it is listed all the same.
        _ = try store.addSchemaPoint(
            profileID: profile, name: "d", note: "", takenAt: day(1), coverageJSON: "[]", copy: "{}", limit: 1_000
        )
        #expect(try points.all(of: profile).map(\.coverage) == [nil])
    }

    @Test func connectionsToOneDatabaseHaveTheirOwnPoints() throws {
        let (store, points) = try make(), other = UUID()
        try store.save(ConnectionProfile(id: other, driverID: "postgres", name: "Shop"))
        try points.add(Compared.snapshot(.postgres, [notes]), for: profile, name: "a", note: "")
        let kept = try points.add(Compared.snapshot(.postgres, [notes]), for: other, name: "b", note: "")
        #expect(try points.all(of: profile).map(\.name) == ["a"])
        try store.deleteProfile(id: profile)
        #expect(try points.all(of: profile).isEmpty)
        #expect(try points.all(of: other) == [kept])
    }
}
