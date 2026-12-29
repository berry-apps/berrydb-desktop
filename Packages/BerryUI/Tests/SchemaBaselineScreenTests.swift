import BerryCore
import BerryCredentials
import BerryDriverKit
import BerryDriverSQLite
import BerryStore
import Foundation
import SwiftUI
import Testing

@testable import BerryGraph
@testable import BerryUI

/// A connection with a baseline in a store of its own, whose present schema
/// the test decides.
@MainActor final class PinnedShop {
    let store: BerryStore
    let baselines: SchemaBaselines
    let profile: ConnectionProfile
    var current: SchemaSnapshot
    var manual: SchemaBaselineModel.Manual?
    /// What a check asked for by hand throws.
    var failure: (any Error)?
    /// What the store throws when it is asked for the baseline.
    var storeFailure: (any Error)?
    /// Runs after a baseline was pinned by hand, before the screen hears of it.
    var onPinned: @MainActor () -> Void = {}
    /// Runs after a check asked for by hand was stored, before the screen
    /// hears of it.
    var onChecked: @MainActor () async throws -> Void = {}
    private var version = 0

    init(_ tables: [SchemaSnapshot.Object], driver: String = "postgres") throws {
        profile = ComparedShops.profile("Shop", driver: driver)
        let store = try BerryStore(path: ":memory:")
        self.store = store
        baselines = SchemaBaselines(store: store)
        current = PinnedShop.schema(tables, day: 1, driver == "sqlserver" ? .sqlserver : .postgres)
        try store.save(profile)
    }

    static func day(_ number: Double) -> Date { Date(timeIntervalSince1970: 1_797_000_000 + number * 86_400) }

    static func schema(
        _ tables: [SchemaSnapshot.Object], day number: Double, _ engine: SchemaSnapshot.Engine = .postgres, seesEverything: Bool = true
    ) -> SchemaSnapshot {
        SchemaSnapshot(
            engine: engine, version: "17.2", readAt: day(number), schemas: ["public"], objects: tables,
            facts: CatalogFacts(database: "shop", collation: "C", seesEverything: seesEverything)
        )
    }

    func pin(_ source: SchemaBaseline.Source = .now) throws {
        try baselines.pin(current, from: source, for: profile.id, at: current.readAt)
        try check()
    }

    /// The schema is this one from that day on, and was checked. When
    /// only the rights are another, it is not listed anew.
    func change(
        to tables: [SchemaSnapshot.Object], day number: Double, seesEverything: Bool = true, isListedAnew: Bool = true
    ) throws {
        current = Self.schema(tables, day: number, current.engine, seesEverything: seesEverything)
        if isListedAnew { version += 1 }
        try check()
    }

    private func check() throws {
        guard let start = try baselines.baseline(of: profile.id) else { return }
        try baselines.check(current, since: start, at: current.readAt)
    }

    func model() -> SchemaBaselineModel {
        let (id, baselines) = (profile.id, self.baselines)
        var work = SchemaBaselineModel.Work()
        work.manual = { self.manual }
        work.version = { return [self.version] }
        work.load = {
            if let failure = self.storeFailure { throw failure }
            return try baselines.baseline(of: id)
        }
        work.copy = { baseline in try SchemaSideFile(name: "Baseline", data: baselines.copy(of: baseline)) }
        work.recorded = { _ in self.current }
        work.pin = { _ in
            if let failure = self.failure { throw failure }
            try self.pin()
            self.onPinned()
            return SchemaBaselineModel.Answer(baseline: try baselines.baseline(of: id), read: self.current)
        }
        work.check = {
            if let failure = self.failure { throw failure }
            try self.check()
            let answer = SchemaBaselineModel.Answer(baseline: try baselines.baseline(of: id), read: self.current)
            try await self.onChecked()
            return answer
        }
        work.decide = { baseline, decision, shown in
            try baselines.check(shown, since: baseline, deciding: decision(), at: shown.readAt)
        }
        work.remove = { try baselines.remove(of: id, at: self.current.readAt) }
        return SchemaBaselineModel(profile: profile, work: work)
    }
}

/// `DriverRegistry` is shared, so these run one after another.
@MainActor
@Suite("Schema baseline screen", .serialized)
struct SchemaBaselineScreenTests {
    private let orders = ComparedShops.table("orders", [("id", "bigint")])
    private let wider = ComparedShops.table("orders", [("id", "bigint"), ("note", "text")])
    private let notes = ComparedShops.table("notes", [("id", "bigint")])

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

    private func listed(_ model: SchemaBaselineModel) async throws {
        try await wait { model.compare?.phase == .done }
    }

    // MARK: In a window

    @Test("Cases 1, 5, 6, 7 and 15: an index added by another client counts at the next reading, until it is gone")
    func aRecordedConnectionIsCheckedByItself() async throws {
        let file = try ComparedShops.makeFile()
        defer { try? FileManager.default.removeItem(at: file) }
        try await ComparedShops.run("CREATE TABLE orders (id INTEGER PRIMARY KEY, total REAL)", on: file)
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let profile = ConnectionProfile(driverID: "sqlite", name: "Shop", filePath: file.path)
        vm.save(profile: profile, secrets: ConnectionSecrets())
        await vm.connect(profile: profile)
        vm.openScreen("schemaBaseline")
        let screen = try #require(vm.schemaBaselineScreen)
        await screen.refresh()
        #expect(screen.canPin && screen.manual == nil && screen.baseline == nil && vm.pinnedSchema == nil)

        screen.pin(.now)
        try await wait { !screen.isBusy }
        #expect(screen.phase == .idle)
        #expect(vm.pinnedSchema?.check?.counted == 0 && !SchemaBaselineBadge.isShown(vm.pinnedSchema?.check))
        #expect(SchemaBaselineText.result(screen.baseline?.check) == "The schema matches the baseline.")

        try await ComparedShops.run("CREATE INDEX orders_total ON orders (total)", on: file)
        await vm.harvestGraphNow(reason: .ownDDL)
        try await wait { vm.pinnedSchema?.check?.counted == 1 }
        #expect(SchemaBaselineBadge.isShown(vm.pinnedSchema?.check))
        #expect(vm.schemaDrifts.map(\.endedAt) == [nil])
        try await wait { screen.open.count == 1 }

        screen.accept(screen.open)
        try await wait { vm.pinnedSchema?.check?.counted == 0 }
        #expect(
            !SchemaBaselineBadge.isShown(vm.pinnedSchema?.check) && vm.schemaDrifts.map(\.reason) == [.accepted],
            "\(screen.decisionFailure ?? "no failure"), the screen counts \(String(describing: screen.baseline?.check?.counted))"
        )
        try await wait { screen.open.isEmpty }

        try await ComparedShops.run("DROP INDEX orders_total", on: file)
        await vm.harvestGraphNow(reason: .ownDDL)
        try await wait { vm.pinnedSchema?.accepted.isEmpty == true }
        #expect(vm.pinnedSchema?.check?.counted == 0 && vm.schemaDrifts.count == 1)

        await screen.remove()
        #expect(screen.baseline == nil && screen.compare == nil && vm.pinnedSchema == nil)
        #expect(vm.schemaDrifts.count == 1)
        vm.closeTab(id: "tool:schemaBaseline")
        #expect(vm.schemaBaselineScreen == nil)
        vm.disconnect()
    }

    /// A pass and an answer of the person each read the baseline again, and the
    /// reading that began first can end last.
    @Test func anOlderReadingOfTheBaselineIsLeftOut() async throws {
        let file = try ComparedShops.makeFile()
        defer { try? FileManager.default.removeItem(at: file) }
        try await ComparedShops.run("CREATE TABLE orders (id INTEGER PRIMARY KEY, total REAL)", on: file)
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let profile = ConnectionProfile(driverID: "sqlite", name: "Shop", filePath: file.path)
        vm.save(profile: profile, secrets: ConnectionSecrets())
        await vm.connect(profile: profile)
        defer { vm.disconnect() }
        vm.openScreen("schemaBaseline")
        let screen = try #require(vm.schemaBaselineScreen)
        screen.pin(.now)
        try await wait { !screen.isBusy }
        await vm.harvestCoordinator?.waitUntilIdle(profileID: profile.id)
        #expect(vm.pinnedSchema != nil)

        let gate = HoldGate()
        let older = Task {
            await vm.reloadSchemaBaseline { baselines, id in
                let found = WorkspaceViewModel.StoredBaseline(baselines, of: id)
                await gate.hold()
                return found
            }
        }
        await gate.waitUntilHeld()
        try SchemaBaselines(store: #require(vm.store)).remove(of: profile.id, at: Date())
        await vm.reloadSchemaBaseline()
        #expect(vm.pinnedSchema == nil)
        await gate.release()
        _ = await older.value
        #expect(vm.pinnedSchema == nil)
    }

    @Test("Case 14, two windows: the recorded schema is pinned after the pass of another window, not during it")
    func pinningWaitsForAPassOfAnotherWindow() async throws {
        let file = try ComparedShops.makeFile()
        defer { try? FileManager.default.removeItem(at: file) }
        try await ComparedShops.run("CREATE TABLE orders (id INTEGER PRIMARY KEY)", on: file)
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let profile = ConnectionProfile(driverID: "sqlite", name: "Shop", filePath: file.path)
        vm.save(profile: profile, secrets: ConnectionSecrets())
        await vm.connect(profile: profile)
        defer { vm.disconnect() }
        vm.openScreen("schemaBaseline")
        let screen = try #require(vm.schemaBaselineScreen)
        await screen.refresh()
        await vm.harvestCoordinator?.waitUntilIdle(profileID: profile.id)

        // Pinning asks for a pass of its own, which waits for this place. The
        // other window asks for its next pass before that one is over.
        let gate = vm.passGate
        try await gate.enter(profileID: profile.id)
        screen.pin(.now)
        try await wait(for: 1, at: gate)
        let other = Task { try await gate.enter(profileID: profile.id) }
        try await wait(for: 2, at: gate)
        await gate.leave(profileID: profile.id)
        try await other.value
        try await wait(for: 1, at: gate)
        #expect(screen.phase == .pinning)
        let store = try #require(vm.store)
        #expect(try SchemaBaselines(store: store).baseline(of: profile.id) == nil)

        await gate.leave(profileID: profile.id)
        try await wait { !screen.isBusy }
        #expect(screen.phase == .idle && screen.baseline?.check?.counted == 0)
    }

    /// Until so many wait for a place.
    private func wait(for count: Int, at gate: HarvestPassGate) async throws {
        let deadline = ContinuousClock.now + .seconds(240)
        while await gate.waitingCount != count {
            guard ContinuousClock.now < deadline else {
                Issue.record("\(count) never waited for a place")
                return
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    @Test("Case 14: a production connection is read only when somebody asks, and its schema is not kept")
    func aProductionConnectionIsCheckedByHand() async throws {
        let file = try ComparedShops.makeFile()
        defer { try? FileManager.default.removeItem(at: file) }
        try await ComparedShops.run("CREATE TABLE orders (id INTEGER PRIMARY KEY)", on: file)
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let profile = ConnectionProfile(driverID: "sqlite", name: "Shop", envColor: "production", filePath: file.path)
        vm.save(profile: profile, secrets: ConnectionSecrets())
        await vm.connect(profile: profile)
        vm.openScreen("schemaBaseline")
        let screen = try #require(vm.schemaBaselineScreen)
        #expect(screen.manual == .production && screen.canPin)
        screen.pin(.now)
        try await wait { !screen.isBusy }
        #expect(screen.phase == .idle && screen.baseline?.check?.counted == 0)

        try await ComparedShops.run("CREATE TABLE notes (id INTEGER PRIMARY KEY)", on: file)
        #expect(vm.pinnedSchema?.check?.counted == 0)
        screen.checkNow()
        try await wait { !screen.isBusy }
        #expect(screen.phase == .idle && vm.pinnedSchema?.check?.counted == 1)
        try await listed(screen)
        #expect(screen.open.map(\.id.name) == ["notes"])
        let store = try #require(vm.store)
        #expect(try store.schemaGraphState(profileID: profile.id)?.lastCheckedAt == nil)

        // Opened again, there is no schema to list the differences from.
        vm.closeTab(id: "tool:schemaBaseline")
        vm.openScreen("schemaBaseline")
        let again = try #require(vm.schemaBaselineScreen)
        await again.refresh()
        #expect(again.baseline?.check?.counted == 1 && again.compare == nil)
        vm.intelligenceEntitled = false
        #expect(again.manual == .noLicence && again.canPin)
        vm.disconnect()
    }

    @Test("Case 14: a connection that is not saved has no baseline, and the window says why")
    func withoutAConnectionThereIsNothingToPin() async throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.openScreen("schemaBaseline")
        let screen = try #require(vm.schemaBaselineScreen)
        vm.openScreen("schemaBaseline")
        #expect(vm.schemaBaselineScreen === screen && vm.tabs.count == 1)
        await screen.refresh()
        #expect(!screen.canPin && screen.isLoaded)
        screen.pin(.now)
        #expect(screen.phase == .idle)
        let words = SchemaBaselineModel.Manual.allCases.map(SchemaBaselineText.manual)
        #expect(Set(words).count == words.count)
    }

    // MARK: The model

    @Test("Cases 7 and 8: an accepted difference stays listed and counts again when the table changes")
    func anAnswerIsKept() async throws {
        let shop = try PinnedShop([orders, notes])
        try shop.pin()
        try shop.change(to: [wider, notes], day: 2)
        let model = shop.model()
        await model.refresh()
        try await listed(model)
        #expect(model.open.map(\.id.name) == ["orders"])
        model.accept(model.open)
        try await wait { model.open.isEmpty }
        #expect(model.isAccepted(orders.key) && model.baseline?.check?.accepted == 1)
        #expect(SchemaBaselineText.result(model.baseline?.check) == "No other differences. Differences accepted as intended: 1.")
        let comparison = try #require(model.compare?.outcome?.comparison)
        #expect(SchemaCompareText.summary(of: comparison, countsDifferences: false) == "Tables and views compared: 2.")
        #expect(SchemaCompareText.summary(of: comparison) == "Tables and views that differ: 1 of 2.")
        model.countAgain([orders.key])
        try await wait { model.open.count == 1 }

        model.accept(model.open)
        try await wait { model.open.isEmpty }
        let narrow = ComparedShops.table("orders", [("id", "integer"), ("note", "text")])
        try shop.change(to: [narrow, notes], day: 3)
        await model.refresh()
        try await wait { model.open.count == 1 }
        #expect(model.baseline?.check?.counted == 1)
    }

    /// What was read here is what the tab lists.
    private func read(_ model: SchemaBaselineModel) async throws {
        await model.refresh()
        model.checkNow()
        try await wait { !model.isBusy }
        try await listed(model)
    }

    @Test("Case 14, two windows: an answer about differences that another window read again is not kept, and the tab asks for a check")
    func anAnswerAfterTheOtherWindow() async throws {
        let shop = try PinnedShop([orders, notes])
        shop.manual = .production
        try shop.pin()
        shop.current = PinnedShop.schema([wider, notes], day: 9)
        let first = shop.model()
        try await read(first)
        #expect(first.open.map(\.id.name) == ["orders"])
        shop.current = PinnedShop.schema([wider], day: 3)
        let second = shop.model()
        try await read(second)
        #expect(second.open.count == 2)

        first.accept(first.open)
        try await wait { first.decisionFailure != nil }
        #expect(first.decisionFailure?.contains("Check Now") == true && first.compare == nil)
        #expect(first.baseline?.check?.counted == 2 && first.baseline?.accepted.isEmpty == true)
        try await read(first)
        first.accept(first.open)
        try await wait { !first.hasOpen }
        #expect(first.decisionFailure == nil && first.baseline?.check?.accepted == 2)
    }

    @Test("Case 14, two windows: an answer that arrives late does not replace the state of a later check")
    func aLateAnswer() async throws {
        let shop = try PinnedShop([orders, notes])
        try shop.pin()
        let model = shop.model()
        await model.refresh()
        shop.onChecked = {
            try shop.change(to: [self.wider], day: 3)
            await model.refresh()
        }
        model.checkNow()
        try await wait { !model.isBusy }
        #expect(model.phase == .idle && model.baseline?.check?.counted == 2)
        #expect(try model.baseline == shop.baselines.baseline(of: shop.profile.id))
    }

    @Test("Case 14, two windows: a check in one keeps the answer given in the other")
    func aCheckAfterTheOtherWindow() async throws {
        let shop = try PinnedShop([orders, notes])
        shop.manual = .production
        try shop.pin()
        shop.current = PinnedShop.schema([wider, notes], day: 9)
        let first = shop.model()
        try await read(first)
        let second = shop.model()
        await second.refresh()
        #expect(second.compare == nil && second.baseline?.check?.counted == 1)
        first.accept(first.open)
        try await wait { !first.hasOpen }
        shop.current = PinnedShop.schema([wider], day: 3)
        try await read(second)
        #expect(second.open.map(\.id.name) == ["notes"] && second.isAccepted(orders.key))
        #expect(second.baseline?.check?.counted == 1)
    }

    @Test("Case 12: accepting all differences leaves out the tables that the account may not see")
    func hiddenTablesAreNotAcceptedWithTheRest() async throws {
        let shop = try PinnedShop([orders, notes], driver: "sqlserver")
        try shop.pin()
        try shop.change(to: [wider], day: 2, seesEverything: false)
        let model = shop.model()
        await model.refresh()
        try await listed(model)
        let entries = try #require(model.compare?.outcome?.comparison.entries)
        #expect(entries.filter(\.isDifference).count == 2 && model.open.map(\.id.name) == ["orders"])
        #expect(entries.filter { model.mayBeHidden($0) }.map(\.id.name) == ["notes"])
        model.accept(model.open)
        try await wait { !model.hasOpen }
        #expect(model.baseline?.accepted.map(\.key.name) == ["orders"] && model.baseline?.check?.problem == .rights)
    }

    @Test("Case 12: an accepted table that is in neither schema now is named, and its answer can be taken back")
    func anAnswerAboutATableThatIsNotListed() async throws {
        let shop = try PinnedShop([orders], driver: "sqlserver")
        try shop.pin()
        try shop.change(to: [orders, notes], day: 2)
        let model = shop.model()
        await model.refresh()
        try await listed(model)
        model.accept(model.open)
        try await wait { model.isAccepted(notes.key) }
        #expect(model.unseenElsewhere.isEmpty)

        try shop.change(to: [orders], day: 3, seesEverything: false)
        await model.refresh()
        try await wait { model.unseenElsewhere == [notes.key] }
        #expect(SchemaBaselineText.unseen(model.unseenElsewhere).contains("notes"))
        model.countAgain(model.unseenElsewhere)
        try await wait { model.baseline?.accepted.isEmpty == true }
        #expect(model.unseenElsewhere.isEmpty && model.baseline?.check?.unchecked == nil)
    }

    @Test("Case 12: an accepted table that is not listed any more is not said to be seen in part")
    func anAcceptedTableIsNotListed() async throws {
        let shop = try PinnedShop([orders, notes], driver: "sqlserver")
        try shop.pin()
        try shop.change(to: [wider, notes], day: 2)
        let model = shop.model()
        await model.refresh()
        try await listed(model)
        model.accept(model.open)
        try await wait { model.isAccepted(orders.key) }
        try shop.change(to: [notes], day: 3, seesEverything: false)
        await model.refresh()
        try await wait { model.compare?.outcome?.comparison.entries.contains { $0.id == orders.key && $0.target == nil } == true }
        // It stands in the list with its answer, so it is not named above it.
        #expect(model.isUnseen(orders.key) && model.unseenElsewhere.isEmpty)
        #expect(SchemaBaselineText.notChecked(isAccepted: true, isGone: true).contains("does not list it"))
        #expect(!SchemaBaselineText.notChecked(isAccepted: true, isGone: false).contains("does not list it"))
    }

    @Test("Case 12: after a failed pass, what is hidden since a lost right stays out of the open differences")
    func aFailedPassAfterALostRight() async throws {
        let shop = try PinnedShop([wider, notes], driver: "sqlserver")
        try shop.pin()
        try shop.change(to: [orders], day: 2, seesEverything: false)
        try shop.baselines.noteFailure(.connectionFailed, of: shop.profile.id, at: PinnedShop.day(3))
        let model = shop.model()
        await model.refresh()
        try await listed(model)
        let entries = try #require(model.compare?.outcome?.comparison.entries)
        #expect(entries.filter(\.isDifference).count == 2 && model.open.isEmpty && !model.hasOpen)
        let check = try #require(model.baseline?.check)
        #expect(check.problem == .failed(code: "connection_failed") && check.unchecked?.count == 2)
        #expect(SchemaBaselineText.result(check).contains("not checked: 2"))
        #expect(SchemaBaselineText.badge(check).contains("not checked: 2"))
        let unchecked = try #require(check.unchecked)
        let rows = SchemaTimelineRow.all([], [], unchecked)
        #expect(rows.map(\.id) == ["unchecked"])
        let moment = try #require(SchemaDriftMoment.all(of: [], unchecked).first)
        #expect(moment.at == PinnedShop.day(2) && SchemaBaselineText.moment(moment).contains("not checked: 2"))
    }

    @Test("Case 12: a right that comes back lists the differences again, though the recorded schema is the same")
    func aRightThatComesBack() async throws {
        let shop = try PinnedShop([orders, notes], driver: "sqlserver")
        shop.current = PinnedShop.schema([orders, notes], day: 1, .sqlserver, seesEverything: false)
        try shop.pin()
        try shop.change(to: [orders], day: 2, seesEverything: false)
        let model = shop.model()
        await model.refresh()
        try await listed(model)
        #expect(model.open.isEmpty && model.baseline?.check?.problem == .hidden(1))
        try shop.change(to: [orders], day: 3, isListedAnew: false)
        await model.refresh()
        try await wait { model.open.map(\.id.name) == ["notes"] }
        #expect(model.baseline?.check?.counted == 1)
    }

    @Test("Case 8, two windows: an answer that another window made void is told, and both choices of what to ignore are kept")
    func whatTheOtherWindowIgnores() async throws {
        let shop = try PinnedShop([orders, notes])
        try shop.pin()
        var rules = TableRules()
        var column = TableRules.Column(name: "id")
        column.comment = "Number"
        rules.columns = [column]
        try shop.change(to: [ComparedShops.table("orders", [("id", "bigint"), ("note", "text")], rules: rules), notes], day: 2)
        let (first, second) = (shop.model(), shop.model())
        for model in [first, second] {
            await model.refresh()
            try await listed(model)
        }
        let other = try #require(second.compare)
        other.setIgnored(.comments, true)
        try await wait { second.baseline?.ignored == [.comments] }

        first.accept(first.open)
        try await wait { first.decisionFailure != nil }
        #expect(first.baseline?.check?.counted == 1 && first.baseline?.accepted.isEmpty == true)
        try await wait { first.compare?.ignored == [.comments] && first.compare?.phase == .done }
        first.accept(first.open)
        try await wait { !first.hasOpen }
        #expect(first.decisionFailure == nil && first.baseline?.check?.accepted == 1)

        // The second window adds to what the first one chose since.
        let own = try #require(first.compare)
        own.setIgnored(.names, true)
        try await wait { first.baseline?.ignored == [.comments, .names] }
        try await wait { other.phase == .done }
        other.setIgnored(.collation, true)
        try await wait { second.baseline?.ignored == [.comments, .names, .collation] }
        try await wait { second.compare?.ignored == [.comments, .names, .collation] }
    }

    @Test("Case 11: a store that does not answer leaves what was shown, and is not taken for a baseline that cannot be read")
    func aStoreThatDoesNotAnswer() async throws {
        let shop = try PinnedShop([orders])
        try shop.pin()
        let model = shop.model()
        await model.refresh()
        shop.storeFailure = DriverError.connectionLost("busy")
        await model.refresh()
        #expect(!model.isUnreadable && model.baseline?.check?.counted == 0 && model.failure != nil)
        shop.storeFailure = nil
        await model.refresh()
        #expect(model.failure == nil && model.baseline != nil)
        shop.storeFailure = SchemaBaselines.Refusal.unreadable
        await model.refresh()
        #expect(model.isUnreadable && model.baseline == nil)
    }

    @Test("Case 11: a baseline that cannot be read is not taken for none, and can be removed")
    func anUnreadableBaselineIsTold() async throws {
        let shop = try PinnedShop([orders])
        let record = SchemaBaselineRecord(
            profileID: shop.profile.id, sourceJSON: "{}", takenAt: PinnedShop.day(1), pinnedAt: PinnedShop.day(1), settingsJSON: "[]",
            acceptedJSON: "[]"
        )
        try shop.store.pinSchemaBaseline(record, copy: "{}")
        let model = shop.model()
        await model.refresh()
        #expect(model.isUnreadable && model.baseline == nil && model.isLoaded)
        await model.remove()
        #expect(!model.isUnreadable)
        #expect(try shop.store.schemaBaseline(profileID: shop.profile.id) == nil)
    }

    @Test("Case 10: a baseline that was written just before pinning was cancelled is shown")
    func cancellingAfterTheBaselineWasWritten() async throws {
        let shop = try PinnedShop([orders])
        let model = shop.model()
        await model.refresh()
        shop.onPinned = { model.cancel() }
        model.pin(.now)
        try await wait { model.baseline != nil }
        #expect(!model.isBusy)
        #expect(try model.baseline == shop.baselines.baseline(of: shop.profile.id))
    }

    @Test("Case 4: the source of a baseline is the plain name of the connection, also when two have the same")
    func theSourceNamesNoHost() async throws {
        let files = [try ComparedShops.makeFile(), try ComparedShops.makeFile()]
        defer { for file in files { try? FileManager.default.removeItem(at: file) } }
        for file in files { try await ComparedShops.run("CREATE TABLE orders (id INTEGER PRIMARY KEY)", on: file) }
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let profiles = files.map { ConnectionProfile(driverID: "sqlite", name: "Shop", filePath: $0.path) }
        for profile in profiles { vm.save(profile: profile, secrets: ConnectionSecrets()) }
        await vm.connect(profile: profiles[0])
        vm.openScreen("schemaBaseline")
        let screen = try #require(vm.schemaBaselineScreen)
        await screen.refresh()
        screen.pin(.connection(profiles[1].id))
        try await wait { !screen.isBusy }
        #expect(screen.phase == .idle && screen.baseline?.source == .connection(name: "Shop"))
        vm.disconnect()
    }

    @Test("Case 7: what is ignored is kept with the baseline")
    func whatIsIgnoredIsKept() async throws {
        let shop = try PinnedShop([orders])
        try shop.pin()
        let model = shop.model()
        await model.refresh()
        try await listed(model)
        try #require(model.compare).setIgnored(.comments, true)
        try await wait { model.baseline?.ignored == [.comments] }
        let again = shop.model()
        await again.refresh()
        #expect(again.compare?.ignored == [.comments])
    }

    @Test("Cases 10 and 11: a reading that failed leaves the baseline as it was")
    func aFailedReadingReplacesNothing() async throws {
        let shop = try PinnedShop([orders])
        try shop.pin()
        let model = shop.model()
        await model.refresh()
        let before = model.baseline
        shop.failure = SchemaSidesReader.SideFailure(side: .target, error: DriverError.connectionLost("The server closed the connection."))
        let starts: [@MainActor () -> Void] = [{ model.pin(.now) }, { model.checkNow() }]
        for start in starts {
            start()
            try await wait { !model.isBusy }
            guard case let .failed(reason) = model.phase else {
                Issue.record("\(model.phase)")
                return
            }
            #expect(reason.contains("The schema could not be read."))
            #expect(model.baseline?.id == before?.id)
        }
        shop.failure = SchemaBaselines.Refusal.notWhole(.timeout)
        model.pin(.now)
        try await wait { !model.isBusy }
        #expect(model.phase == .failed("The schema could not be read completely, so nothing was pinned: reading the schema took too long."))
    }

    @Test("Case 19: a schema that is too large to be kept is refused in words of its own")
    func aSchemaThatIsTooLargeIsNoBaseline() async throws {
        let shop = try PinnedShop([orders])
        shop.failure = SchemaFile.Failure.tooLarge
        let model = shop.model()
        await model.refresh()
        model.pin(.now)
        try await wait { !model.isBusy }
        guard case let .failed(reason) = model.phase else {
            Issue.record("\(model.phase)")
            return
        }
        #expect(reason.contains("64 MB") && reason.contains("Nothing was changed."), "\(reason)")
        #expect(model.baseline == nil)
    }

    // MARK: Words

    @Test("Cases 11 to 13 and 18: only a whole check says that the schema matches")
    func aCheckThatIsNotWholeNeverSaysThatItMatches() {
        let problems: [SchemaBaseline.Problem] = [
            .failed(code: "connection_failed"), .failed(code: "of a later version"), .notRead(2), .schemas(["audit"]), .rights, .engine,
            .hidden(2), .unreadable, .notCompared,
        ]
        let day = SchemaCompareText.text(PinnedShop.day(1))
        for problem in problems {
            var check = SchemaBaseline.Check(at: PinnedShop.day(1))
            check.problem = problem
            #expect(SchemaBaselineBadge.isShown(check))
            let text = SchemaBaselineText.result(check)
            #expect(text.hasPrefix("The last check did not finish: ") && !text.contains("matches"), "\(text)")
            let badge = SchemaBaselineText.badge(check)
            #expect(badge.contains("did not finish") && badge.contains(day), "\(badge)")
            #expect(SchemaBaselineText.symbol(check) != "checkmark.circle")
            #expect(SchemaBaselineText.times(check).contains("No check has finished yet."))
            check.counted = 3
            #expect(SchemaBaselineText.result(check).contains("differ from the baseline: 3"))
        }
        var old = SchemaBaseline.Check(at: PinnedShop.day(1))
        old.counted = 2
        #expect(SchemaBaselineText.badge(old) == "Tables and views that differ from the baseline: 2. Last check: \(day).")
        #expect(SchemaBaselineText.badge(nil).contains("cannot read it"))
        var unsure = SchemaBaseline.Check(at: PinnedShop.day(1))
        unsure.isSure = false
        #expect(SchemaBaselineText.result(unsure) == "No differences in what could be compared.")
        #expect(SchemaBaselineText.symbol(unsure) == "questionmark.circle" && !SchemaBaselineBadge.isShown(unsure))
        #expect(!SchemaBaselineBadge.isShown(nil))
        #expect(SchemaBaselineText.result(nil).contains("not checked"))
    }

    @Test("Cases 2 to 4: the window says where the baseline is from and when it was taken")
    func theSourceIsTold() throws {
        let shop = try PinnedShop([orders])
        let day = SchemaCompareText.text(PinnedShop.day(1))
        for (source, words) in [
            (SchemaBaseline.Source.now, "of this connection"), (.recorded, "from its history"), (.file(name: "shop.json"), "shop.json"),
            (.connection(name: "Staging"), "Staging"),
        ] {
            try shop.pin(source)
            let baseline = try #require(try shop.baselines.baseline(of: shop.profile.id))
            let text = SchemaBaselineText.source(baseline)
            #expect(text.contains(words) && text.contains(day), "\(text)")
        }
    }

    @Test("Case 6: both moments stand in the timeline, above the change that the same check recorded")
    func bothMomentsAreOnTheTimeline() throws {
        let shop = try PinnedShop([orders])
        try shop.pin()
        try shop.change(to: [wider], day: 3)
        try shop.change(to: [orders], day: 5)
        let drifts = try shop.baselines.drifts(of: shop.profile.id)
        func mark(_ id: Int64) -> SchemaChangeRecord {
            SchemaChangeRecord(
                id: id, profileID: shop.profile.id, at: PinnedShop.day(Double(id)), added: 0, changed: 1, removed: 0,
                relationsAdded: 0, relationsRemoved: 0
            )
        }
        let number = try #require(drifts.first?.id)
        let rows = SchemaTimelineRow.all([mark(5), mark(4), mark(3), mark(1)], drifts).map(\.id)
        #expect(rows == ["end \(number)", "mark 5", "mark 4", "begin \(number)", "mark 3", "mark 1"])
        #expect(SchemaTimelineRow.all([], drifts).count == 2)
        #expect(SchemaDriftMoment.all(of: drifts).map(\.kind) == [.ended(.matched), .began])
    }
}

/// Every state of the baseline of a connection, for a person to look at.
@MainActor
@Suite("Schema baseline pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct SchemaBaselinePictures {
    private static let wide = CGSize(width: 1_100, height: 700)
    private static let narrow = CGSize(width: 620, height: 420)

    private let orders = ComparedShops.table("orders", [("id", "bigint"), ("total", "numeric(10,2)")])
    private let wider = ComparedShops.table("orders", [("id", "bigint"), ("total", "numeric(12,2)")])
    private let notes = ComparedShops.table("notes", [("id", "bigint")])

    private func write(_ name: String, _ model: SchemaBaselineModel, selecting table: String? = nil) async throws {
        await model.refresh()
        let deadline = ContinuousClock.now + .seconds(240)
        while let compare = model.compare, compare.phase != .done {
            guard ContinuousClock.now < deadline else {
                Issue.record("no result for \(name)")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        if let table { model.compare?.selectedID = SchemaObjectKey(database: "public", name: table, kind: "table") }
        for (suffix, size) in [("", Self.wide), ("-narrow", Self.narrow)] {
            try await ViewSnapshot.write("baseline-\(name)\(suffix)", size: size, settle: .milliseconds(400), SchemaBaselineView(model: model, onClose: {}))
        }
        model.close()
    }

    @Test func everyState() async throws {
        let shop = try PinnedShop([orders, notes])
        try await write("start", shop.model())
        shop.manual = .production
        try await write("start-production", shop.model())
        shop.manual = .unsaved
        try await write("unsaved", shop.model())
        shop.manual = nil
        try shop.pin(.connection(name: "Staging"))
        try await write("matches", shop.model())
        try shop.change(to: [wider], day: 2)
        try await write("differs", shop.model(), selecting: "orders")
        shop.manual = .noLicence
        try await write("not-listed", shop.model())
        shop.manual = nil

        let model = shop.model()
        await model.refresh()
        let baseline = try #require(model.baseline)
        let comparison = try SchemaComparison(source: shop.baselines.schema(of: baseline), target: shop.current)
        let accepted = comparison.entries.filter { $0.id.name == "orders" }.map { SchemaBaselines.accepted($0, in: comparison) }
        try shop.baselines.check(shop.current, since: baseline, deciding: .accept(accepted), at: PinnedShop.day(2))
        try await write("accepted", shop.model(), selecting: "orders")
        try shop.baselines.noteFailure(.connectionFailed, of: shop.profile.id, at: PinnedShop.day(3))
        try await write("not-finished", shop.model())

        let hiding = try PinnedShop([wider, notes], driver: "sqlserver")
        try hiding.pin()
        try hiding.change(to: [wider], day: 2, seesEverything: false)
        try await write("not-checked", hiding.model(), selecting: "notes")
    }

    @Test func theBadge() async throws {
        var checks: [(String, SchemaBaseline.Check?)] = [("unreadable", nil)]
        let states: [(String, Int, SchemaBaseline.Problem?)] = [("counted", 12, nil), ("failed", 0, .rights), ("both", 3, .rights)]
        for (name, counted, problem) in states {
            var check = SchemaBaseline.Check(at: PinnedShop.day(1))
            check.counted = counted
            check.problem = problem
            checks.append((name, check))
        }
        for (name, check) in checks {
            try await ViewSnapshot.write("baseline-badge-\(name)", size: CGSize(width: 90, height: 40), SchemaBaselineBadge(check: check, open: {}))
        }
    }

    @Test func theTimeline() async throws {
        let shop = try PinnedShop([orders, notes])
        try shop.pin()
        try shop.change(to: [wider, notes], day: 3)
        try shop.change(to: [orders, notes], day: 5)
        try shop.change(to: [wider, notes], day: 7)
        let hiding = try PinnedShop([orders, notes], driver: "sqlserver")
        try hiding.pin()
        try hiding.change(to: [orders], day: 6, seesEverything: false)
        let unchecked = try hiding.baselines.baseline(of: hiding.profile.id)?.check?.unchecked
        let drifts = try shop.baselines.drifts(of: shop.profile.id)
        let marks = [7.0, 5, 3, 1].map { number in
            SchemaChangeRecord(
                id: Int64(number), profileID: shop.profile.id, at: PinnedShop.day(number), added: 0, changed: 1, removed: 0,
                relationsAdded: 0, relationsRemoved: 0
            )
        }
        for (suffix, size) in [("", Self.wide), ("-narrow", Self.narrow)] {
            try await ViewSnapshot.write("baseline-timeline\(suffix)", size: size, settle: .milliseconds(400), TimeMachineView(
                schema: .checked, marks: { _ in marks }, entries: { _, _, _ in ([], nil) }, reveal: { _ in nil },
                drifts: drifts, unchecked: unchecked, openBaseline: {}, onClose: {}
            ))
        }
    }
}
