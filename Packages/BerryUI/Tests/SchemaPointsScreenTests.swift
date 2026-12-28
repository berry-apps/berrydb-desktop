@testable import BerryCore
import BerryCredentials
import BerryDriverKit
import BerryDriverTestKit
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
        let file = try ComparedShops.makeFile()
        defer { try? FileManager.default.removeItem(at: file) }
        try await ComparedShops.run("CREATE TABLE orders (id INTEGER PRIMARY KEY, total REAL)", on: file)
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
        await model.saving?.value
        #expect(model.savingFailure == nil && model.screen == .list, "the list says what the point covers")
        let first = try #require(model.points.first)
        #expect(first.name == "First" && first.note == "Before the note" && first.coverage?.objects == 1)
        #expect(first.coverage?.database == file.lastPathComponent && vm.pinnedSchema == nil)

        // The version of a recorded change.
        try await ComparedShops.run("ALTER TABLE orders ADD COLUMN note TEXT", on: file)
        await vm.harvestGraphNow(reason: .userAction)
        await vm.harvestCoordinator?.waitUntilIdle(profileID: profile.id)
        let mark = try #require(try await vm.timelineSnapshots().first)
        model.show(.new(.change(at: mark.at)))
        model.name = "Second"
        model.save()
        await model.saving?.value
        #expect(model.savingFailure == nil && model.points.map(\.name) == ["Second", "First"])
        #expect(model.points.first?.takenAt == mark.at)

        try #require(vm.store).deleteSchemaGraph(profileID: profile.id)
        await model.load()
        let second = try #require(model.points.first)
        model.compare(second, with: first)
        let compare = try #require(vm.schemaCompare)
        try await until { await !compare.isRunning }
        #expect(compare.source.origin == .point(first) && compare.target.origin == .point(second))
        #expect(compare.outcome?.comparison.entries.map(\.outcome) == [.different])
        #expect(compare.outcome?.comparison.entries.first?.definition?.columnsAdded == ["note"])
        #expect(compare.outcome?.writableTarget == nil)

        model.compare(second, with: nil)
        try await until { await !compare.isRunning }
        #expect(compare.target.origin == .now && compare.outcome?.comparison.differences == 0)
        #expect(compare.outcome?.writableTarget?.id == profile.id)
        vm.disconnect()
    }

    /// Nothing of it is recorded, so the schema is read for the point alone.
    @Test func aProductionConnectionIsNamedWithoutAHistory() async throws {
        let file = try ComparedShops.makeFile()
        defer { try? FileManager.default.removeItem(at: file) }
        try await ComparedShops.run("CREATE TABLE orders (id INTEGER PRIMARY KEY)", on: file)
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let profile = ConnectionProfile(driverID: "sqlite", name: "Shop", envColor: "production", filePath: file.path)
        vm.save(profile: profile, secrets: ConnectionSecrets())
        await vm.connect(profile: profile)
        let model = SchemaPointsModel(work: vm.schemaPointsWork(of: profile.id))
        #expect(model.work.refusal() == nil)
        model.show(.new(.present))
        model.name = "Release"
        model.save()
        await model.saving?.value
        #expect(model.savingFailure == nil && model.points.map { $0.coverage?.objects } == [1])
        let store = try #require(vm.store)
        #expect(try store.schemaGraphState(profileID: profile.id)?.lastCheckedAt == nil)

        // The connection is lost while the name is typed.
        model.show(.new(.present))
        model.name = "Later"
        vm.disconnect()
        model.save()
        await model.saving?.value
        #expect(model.savingFailure == SchemaPointText.notOpen && model.name == "Later")
        #expect(vm.schemaPointsWork().refusal() == SchemaPointText.notOpen)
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
        #expect(model.screen == .list && model.savingFailure == nil && model.draft == nil)
        let point = try #require(model.points.first)

        // From the list to the form and back.
        model.show(.edit(point))
        #expect(model.name == "Release")
        model.name = "Release 2"
        model.save()
        await model.saving?.value
        #expect(model.screen == .list && model.points.map(\.name) == ["Release 2"])
        await model.delete(point)
        #expect(model.points.isEmpty && model.failure == nil)
    }

    @Test func whatWasTypedWaitsWhileThereIsMadeRoom() async throws {
        let version = SchemaPointsModel.Version.change(at: day(1))
        let store = try makeStore()
        let old = try add("Old", day: 1, in: store)
        let kept = Kept()
        kept.failure = SchemaPointsFull(used: 99_000_000, needed: 2_000_000, limit: 100_000_000)
        var work = SchemaPointsModel.Work()
        work.load = { try SchemaPoints(store: store).all(of: shop.id) }
        work.add = { _, name, _ in
            if let failure = kept.failure { throw failure }
            _ = try add(name, day: 2, in: store)
        }
        work.delete = { try SchemaPoints(store: store).delete($0) }
        let model = SchemaPointsModel(work: work)
        let long = String(repeating: "a", count: 300)
        model.show(.new(version))
        (model.name, model.note) = (long, "b")
        model.save()
        await model.saving?.value
        model.show(.list)
        #expect(model.draft == SchemaPointsModel.Draft(version: version, name: long, note: "b") && model.name.isEmpty)
        model.show(.edit(old))
        #expect(model.name == "Old")
        model.back()
        await model.delete(old)
        kept.failure = nil
        model.show(.new(version))
        #expect(model.name == long && model.note == "b" && model.draft == nil)
        model.save()
        await model.saving?.value
        #expect(model.points.map(\.name.count) == [SchemaPointsModel.longestName])

        // A closed sheet forgets it.
        kept.failure = CancellationError()
        model.show(.new(version))
        model.name = "a"
        model.save()
        await model.saving?.value
        model.show(.list)
        model.close()
        model.show(.new(version))
        #expect(model.name.isEmpty)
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
        #expect(SchemaPointText.dateAndSize(point).contains(point.storedBytes.formatted(.byteCount(style: .file))))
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
            sources: SchemaSideSources(points: { id in
                var work = SchemaPointsModel.Work()
                work.load = { try SchemaPoints(store: store).all(of: id) }
                return work
            }),
            read: { source, _, _ in (try source.origin.point.map { try SchemaPoints(store: store).schema(of: $0.id) } ?? now, now) }
        )
        model.choose(other.id, for: .target)
        model.save(as: "now")
        #expect(kept.comparisons.count == 1 && model.openSavedID != nil)

        await model.loadPoints(of: shop.id)
        #expect(model.sources.points[shop.id] == [point])
        model.source.schema = "audit"
        model.setPoint(point, for: .source)
        #expect(model.source == .init(profileID: shop.id, origin: .point(point)), "a schema that the point does not cover is not kept")
        #expect(model.schemas(on: .source) == ["public"] && model.hasPoint && !model.hasFile)
        #expect(model.side(of: model.source)?.writable == nil)
        model.compare()
        #expect(model.openSavedID == nil, "it is not the comparison that was saved")
        try await until { await model.phase == .done }
        #expect(model.outcome?.name(.source) == "Shop (\(SchemaPointText.title(point)))")
        #expect(model.outcome?.datedName(.source).contains("“Release”") == true)
        model.save(as: "with a point")
        #expect(kept.comparisons.count == 1)
        try SchemaPoints(store: store).change(point.id, name: "Release 2", note: "")
        await model.loadPoints(of: shop.id)
        #expect(model.source.origin.point?.name == "Release 2")
        model.setDate(nil, for: .source)
        #expect(model.source.origin == .now && model.source.profileID == shop.id)
    }

    @Test func pointsWithOneNameAreToldApart() throws {
        let store = try makeStore()
        let names = try [1.0, 2].map { number in
            let point = try add("Release", day: number, in: store)
            return SchemaCompareModel.Side(profile: shop, schema: nil, label: "Shop", origin: .point(point)).name
        }
        #expect(Set(names).count == 2, "\(names)")
    }

    /// Its server can be gone.
    @Test func thePointsOfAConnectionThatIsNotOpenAreRenamedAndDeleted() async throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let store = try #require(vm.store)
        vm.save(profile: shop, secrets: ConnectionSecrets())
        let point = try add("Release", day: 1, in: store)
        let model = SchemaPointsModel(work: vm.makeSchemaSideSources().pointsWork(shop.id))
        model.show(.list)
        await model.load()
        #expect(model.points == [point] && model.work.database() == "shop")
        #expect(model.work.refusal() == SchemaPointText.notOpen)
        await #expect(throws: SchemaSidesReader.Refusal.self) { try await model.work.add(.present, "a", "") }

        model.show(.edit(point))
        model.name = "Release 2"
        model.save()
        await model.saving?.value
        #expect(model.screen == .list && model.points.map(\.name) == ["Release 2"])
        await model.delete(point)
        #expect(model.points.isEmpty && model.hasNone)
        #expect(!SchemaPointsModel(work: vm.schemaPointsWork()).hasNone, "no connection is open that could have some")
        #expect(try store.schemaPoints(profileID: shop.id).isEmpty)
    }

    @Test func aPointThatCannotBeUsedSaysWhy() async throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let store = try #require(vm.store)
        try store.save(shop)
        // A version of the whole database would say that there was no "audit".
        var part = schema([orders], day: 1)
        part.limitedTo = ["public"]
        let point = try SchemaPoints(store: store).add(part, for: shop.id, name: "Release", note: "")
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
        try await ViewSnapshot.write("points-empty", size: size, SchemaPointsSheet(model: SchemaPointsModel(), screen: .list))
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
