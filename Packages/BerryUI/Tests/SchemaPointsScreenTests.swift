@testable import BerryCore
import BerryCredentials
import BerryDriverKit
import BerryDriverSQLite
@testable import BerryStore
import Foundation
import Testing

@testable import BerryGraph
@testable import BerryUI

@MainActor private final class Kept {
    var failure: (any Error)?
    var comparisons: [SavedSchemaComparison] = []
}

/// `DriverRegistry` is shared, so these run one after another.
@MainActor
@Suite("Named points in the schema history", .serialized)
struct SchemaPointsScreenTests {
    private let shop = ComparedShops.profile("Shop")
    private let orders = ComparedShops.table("orders", [("id", "bigint")])

    private func day(_ number: Double) -> Date { Date(timeIntervalSince1970: number * 86_400) }

    private func wait(_ condition: @MainActor () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(240)
        while !(try condition()) {
            guard ContinuousClock.now < deadline else {
                Issue.record("the awaited condition never held")
                return
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func makeStore() throws -> BerryStore {
        let store = try BerryStore(path: ":memory:")
        try store.save(shop)
        return store
    }

    private func schema(_ tables: [SchemaSnapshot.Object], day number: Double) -> SchemaSnapshot {
        SchemaSnapshot(
            engine: .postgres, version: "17.2", readAt: day(number), schemas: ["public"], objects: tables,
            facts: CatalogFacts(database: "shop", collation: "C", seesEverything: true)
        )
    }

    private func add(_ name: String, day number: Double, note: String = "", in store: BerryStore) throws -> SchemaPoint {
        try SchemaPoints(store: store).add(schema([orders], day: number), for: shop.id, name: name, note: note)
    }

    // MARK: In a window

    @Test func aVersionIsNamedFromTheHistoryAndComparedAfterItIsGone() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("points-\(UUID().uuidString).sqlite")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        func run(_ statement: String) async throws {
            let manager = ConnectionManager()
            let session = try await manager.open(ConnectionConfig.sqlite(path: file.path))
            for try await _ in session.connection.execute(statement) {}
            await manager.close(session.id)
        }
        try await run("CREATE TABLE orders (id INTEGER PRIMARY KEY, total REAL)")
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let profile = ConnectionProfile(driverID: "sqlite", name: "Shop", filePath: file.path)
        vm.save(profile: profile, secrets: ConnectionSecrets())
        await vm.connect(profile: profile)
        let model = SchemaPointsModel(work: vm.schemaPointsWork())
        #expect(model.work.refusal() == nil)

        // The present schema.
        model.show(.new(.present))
        model.name = " First "
        model.note = "Before the note"
        model.save()
        try await wait { !model.isSaving }
        #expect(model.savingFailure == nil && model.screen == nil)
        let first = try #require(model.points.first)
        #expect(first.name == "First" && first.note == "Before the note" && first.coverage?.objects == 1)
        #expect(first.coverage?.database == file.lastPathComponent && vm.pinnedSchema == nil)

        // The version of a recorded change.
        try await run("ALTER TABLE orders ADD COLUMN note TEXT")
        await vm.harvestGraphNow(reason: .userAction)
        await vm.harvestCoordinator?.waitUntilIdle(profileID: profile.id)
        let mark = try #require(try await vm.timelineSnapshots().first)
        model.show(.new(.change(at: mark.at)))
        model.name = "Second"
        model.save()
        try await wait { !model.isSaving }
        #expect(model.savingFailure == nil && model.points.map(\.name) == ["Second", "First"])
        #expect(model.points.first?.takenAt == mark.at)

        try #require(vm.store).deleteSchemaGraph(profileID: profile.id)
        await model.load()
        let second = try #require(model.points.first)
        model.compare(second, with: first)
        let compare = try #require(vm.schemaCompare)
        try await wait { !compare.isRunning }
        #expect(compare.source.origin == .point(first) && compare.target.origin == .point(second))
        #expect(compare.outcome?.comparison.entries.map(\.outcome) == [.different])
        #expect(compare.outcome?.comparison.entries.first?.definition?.columnsAdded == ["note"])
        #expect(compare.outcome?.writableTarget == nil)

        model.compare(second, with: nil)
        try await wait { !compare.isRunning }
        #expect(compare.target.origin == .now && compare.outcome?.comparison.differences == 0)
        #expect(compare.outcome?.writableTarget?.id == profile.id)
        vm.disconnect()
    }

    // MARK: The form and the list

    @Test func aFailureKeepsWhatWasTyped() async throws {
        let store = try makeStore()
        let kept = Kept()
        kept.failure = SchemaPointsFull(used: 99_000_000, needed: 2_000_000, limit: 100_000_000)
        var work = SchemaPointsModel.Work()
        work.load = { try SchemaPoints(store: store).all(of: shop.id) }
        work.add = { _, name, note in
            if let failure = kept.failure { throw failure }
            _ = try add(name, day: 1, note: note, in: store)
        }
        work.change = { try SchemaPoints(store: store).change($0, name: $1, note: $2) }
        work.delete = { try SchemaPoints(store: store).delete($0) }
        let model = SchemaPointsModel(work: work)
        model.show(.new(.present))
        #expect(!model.canSave)
        model.name = "  "
        #expect(!model.canSave)
        model.name = "Release"
        model.save()
        await model.saving?.value
        #expect(model.savingFailure?.contains("100 MB") == true && model.savingFailure?.contains("2 MB") == true)
        #expect(model.screen == .new(.present) && model.name == "Release" && model.points.isEmpty)

        kept.failure = nil
        model.save()
        await model.saving?.value
        #expect(model.screen == nil && model.savingFailure == nil)
        let point = try #require(model.points.first)

        // From the list to the form and back.
        model.show(.list)
        model.show(.edit(point))
        #expect(model.name == "Release")
        model.name = "Release 2"
        model.save()
        await model.saving?.value
        #expect(model.screen == .list && model.points.map(\.name) == ["Release 2"])
        await model.delete(point)
        #expect(model.points.isEmpty && model.failure == nil)
    }

    @Test func aCancelledFormDoesNotComeBack() async throws {
        let (started, begin) = AsyncStream.makeStream(of: Void.self)
        var work = SchemaPointsModel.Work()
        work.add = { _, _, _ in
            begin.finish()
            try await Task.sleep(for: .seconds(600))
        }
        let model = SchemaPointsModel(work: work)
        model.show(.new(.present))
        model.name = "a"
        model.save()
        for await _ in started {}
        model.back()
        #expect(model.screen == nil && !model.isSaving)
        model.show(.new(.present))
        await model.saving?.value
        #expect(model.screen == .new(.present) && model.savingFailure == nil)
    }

    @Test func aPointStandsAtTheChangeWhoseVersionItHas() throws {
        let store = try makeStore()
        for (name, number) in [("before", 0.5), ("first", 1), ("between", 2), ("last", 3), ("later", 5)] {
            _ = try add(name, day: number, in: store)
        }
        let marks = [3.0, 1].map { number in
            SchemaChangeRecord(
                id: Int64(number), profileID: shop.id, at: day(number), added: 1, changed: 0, removed: 0, relationsAdded: 0, relationsRemoved: 0
            )
        }
        let points = try SchemaPoints(store: store).all(of: shop.id)
        let found = SchemaPointsModel.points(points, in: marks, checkedAt: day(4)).mapValues { $0.map(\.name) }
        #expect(found == [3: ["last"], 1: ["between", "first"]])
        #expect(SchemaPointsModel.points(points, in: marks, checkedAt: nil).isEmpty)
    }

    @Test func aPointSaysWhatItCovers() throws {
        let store = try makeStore()
        var part = schema([orders, ComparedShops.table("notes", [], unread: .noAnswer)], day: 1)
        part.limitedTo = ["public"]
        let point = try SchemaPoints(store: store).add(part, for: shop.id, name: "a", note: "")
        let lines = SchemaPointText.coverage(point)
        #expect(lines.count == 2 && lines[0].contains("public") && lines[1].contains("1"))
        #expect(SchemaPointText.otherDatabase(point, now: "SHOP") == nil && SchemaPointText.otherDatabase(point, now: nil) == nil)
        #expect(SchemaPointText.otherDatabase(point, now: "archive")?.contains("archive") == true)
        #expect(SchemaPointText.refusal(.production) == nil && SchemaPointText.refusal(nil) == nil)
        #expect(SchemaPointText.refusal(.unsaved) != nil && SchemaPointText.refusal(.otherDatabase) != nil)
    }

    // MARK: As a side

    @Test func aPointIsASideThatIsNeitherWrittenToNorSaved() async throws {
        let store = try makeStore()
        let point = try add("Release", day: 1, in: store)
        let now = schema([orders], day: 2)
        let other = ComparedShops.profile("Staging")
        let kept = Kept()
        let model = SchemaCompareModel(
            source: shop.id, profiles: { [shop, other] }, storedSchemas: { _ in ["audit"] }, storage: .init(save: { kept.comparisons.append($0) }),
            sources: SchemaSideSources(points: { id in (try? SchemaPoints(store: store).all(of: id)) ?? [] }),
            read: { source, _, _ in (try source.origin.point.map { try SchemaPoints(store: store).schema(of: $0.id) } ?? now, now) }
        )
        model.choose(other.id, for: .target)
        model.save(as: "now")
        #expect(kept.comparisons.count == 1 && model.openSavedID != nil)

        await model.sources.loadPoints(of: shop.id)
        #expect(model.sources.points[shop.id] == [point])
        model.source.schema = "audit"
        model.setPoint(point, for: .source)
        #expect(model.source == .init(profileID: shop.id, origin: .point(point)), "a schema that the point does not cover is not kept")
        #expect(model.schemas(on: .source) == ["public"] && model.hasPoint && !model.hasFile)
        #expect(model.side(of: model.source)?.writable == nil)
        model.compare()
        #expect(model.openSavedID == nil, "it is not the comparison that was saved")
        try await wait { model.phase == .done }
        #expect(model.outcome?.name(.source) == "Shop (Release)")
        #expect(model.outcome?.datedName(.source).contains("“Release”") == true)
        model.save(as: "with a point")
        #expect(kept.comparisons.count == 1)
        model.setDate(nil, for: .source)
        #expect(model.source.origin == .now && model.source.profileID == shop.id)
    }

    @Test func aPointThatCannotBeUsedSaysWhy() async throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let store = try #require(vm.store)
        try store.save(shop)
        let point = try add("Release", day: 1, in: store)
        func reason(_ schema: String?) async throws -> String {
            let side = SchemaCompareModel.Side(profile: shop, schema: schema, label: "Shop", origin: .point(point))
            do {
                _ = try await vm.readSchemas([.source: side, .target: side], report: { _, _ in })
                return ""
            } catch {
                return SchemaCompareText.failure(error, "one", "other")
            }
        }
        #expect(try await reason("public").isEmpty)
        #expect(try await reason("audit").contains(SchemaPointText.unreadable(.schemasNotCovered(["audit"]))))
        try SchemaPoints(store: store).delete(point.id)
        #expect(try await reason(nil).contains(SchemaPointText.deleted))
    }
}

/// Pictures for a person to look at.
@MainActor
@Suite("Pictures of named points", .enabled(if: ViewSnapshot.folder != nil))
struct SchemaPointsPictures {
    @Test func theSheetAndTheTimeline() async throws {
        let shop = ComparedShops.profile("Shop")
        let store = try BerryStore(path: ":memory:")
        try store.save(shop)
        let points = SchemaPoints(store: store)
        let orders = ComparedShops.table("orders", [("id", "bigint")])
        for (number, name, note) in [(1.0, "Before the move", "The schema on the old server"), (3, "Release 2.4", "")] {
            let tables = number == 1 ? [orders, ComparedShops.table("notes", [], unread: .noAnswer)] : [orders]
            try points.add(PinnedShop.schema(tables, day: number), for: shop.id, name: name, note: note)
        }
        var work = SchemaPointsModel.Work()
        work.load = { try points.all(of: shop.id) }
        work.database = { "archive" }
        let model = SchemaPointsModel(work: work)
        let size = CGSize(width: 520, height: 520)
        try await ViewSnapshot.write("points-empty", size: size, SchemaPointsSheet(model: model, screen: .list))
        await model.load()
        try await ViewSnapshot.write("points-list", size: size, SchemaPointsSheet(model: model, screen: .list))
        let form = SchemaPointsSheet(model: model, screen: .new(.change(at: PinnedShop.day(1))))
        try await ViewSnapshot.write("points-form", size: CGSize(width: 520, height: 240), form)
        let marks = [3.0, 1].map { number in
            SchemaChangeRecord(
                id: Int64(number), profileID: shop.id, at: PinnedShop.day(number), added: 0, changed: 1, removed: 0,
                relationsAdded: 0, relationsRemoved: 0
            )
        }
        for width in [560.0, 1_000] {
            try await ViewSnapshot.write("points-timeline-\(Int(width))", size: CGSize(width: width, height: 480), settle: .milliseconds(400), TimeMachineView(
                schema: .showing(checked: PinnedShop.day(4), objects: 2), marks: { _ in marks }, entries: { _, _, _ in ([], nil) },
                reveal: { _ in nil }, openBaseline: {}, points: work, onClose: {}
            ))
        }
    }
}
