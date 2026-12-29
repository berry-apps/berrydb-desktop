import AppKit
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import BerryGraph
import BerryStore
import Foundation
import SwiftUI
import Testing
import os

@testable import BerryCore
@testable import BerryUI

/// Object tabs in a workspace on a SQLite file: how they are opened, what
/// leads from one to another, and what else sees them.
@MainActor
@Suite("Object tabs in the workspace")
struct WorkspaceObjectTabTests {
    private static let setup = [
        "CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT NOT NULL)",
        "CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES Customers(id) ON DELETE CASCADE)",
        "INSERT INTO customers (name) VALUES ('An'), ('Binh')",
        "CREATE VIEW names AS SELECT name FROM customers",
        "CREATE TRIGGER touch AFTER INSERT ON orders BEGIN SELECT 1; END",
    ]

    private func withWorkspace(
        profileID: UUID? = UUID(), _ body: (WorkspaceViewModel, SQLiteGridFixture) async throws -> Void
    ) async throws {
        try await SQLiteGridFixture.with(Self.setup, profileID: profileID) { fixture in
            let vm = try WorkspaceViewModel(storePath: ":memory:")
            vm.session = fixture.session
            vm.catalog = SchemaCatalog(session: fixture.session)
            try await vm.refreshObjects()
            try await body(vm, fixture)
        }
    }

    /// The same with connections of their own for the object tabs.
    private func withSideConnections(_ body: (WorkspaceViewModel, SQLiteGridFixture) async throws -> Void) async throws {
        try await SQLiteGridFixture.with(Self.setup, namesFile: true) { fixture in
            let vm = try WorkspaceViewModel(storePath: ":memory:")
            let connections = ObjectConnections(
                reads: MetadataConnections(driverType: { _ in SQLiteDriver.self }), countLimit: hangLimit, readLimit: .seconds(600)
            )
            vm.objectConnections = connections
            vm.session = fixture.session
            vm.catalog = SchemaCatalog(session: fixture.session)
            try await vm.refreshObjects()
            do {
                try await body(vm, fixture)
            } catch {
                await connections.closeAll()
                throw error
            }
            await connections.closeAll()
        }
    }

    private func run(_ sql: String, in fixture: SQLiteGridFixture) async throws {
        for try await _ in fixture.session.connection.execute(sql) {}
    }

    private func listed(_ name: String, in vm: WorkspaceViewModel) throws -> SchemaObject {
        try #require(vm.objects.first { $0.name == name })
    }

    private func shown(_ vm: WorkspaceViewModel) throws -> ObjectTabState {
        guard case .object(let state)? = vm.activeTab else { throw DriverError.notConnected }
        return state
    }

    // MARK: Opening

    @Test func anObjectHasOneTabForBothSections() async throws {
        try await withWorkspace { vm, _ in
            let customers = try listed("customers", in: vm)
            vm.showObject(customers, at: .overview)
            let state = try shown(vm)
            await state.waitUntilRead()
            #expect(vm.tabs.map(\.title) == ["customers – Details"])
            #expect(state.detail.value?.columns.map(\.name) == ["id", "name"])
            // The connection of the fixture is the only one to its database.
            #expect(state.uncounted == .onlyWhenAsked)
            #expect(state.keys.value?.outgoing.isEmpty == true)
            #expect(state.keys.value?.incoming.map(\.source.name) == ["orders"])

            vm.newEditorTab(text: "SELECT 1")
            vm.showObject(customers, at: .definition)
            #expect(vm.tabs.count == 2)
            #expect(try shown(vm) === state)
            #expect(state.section == .definition)
            await state.waitUntilRead()
            #expect(state.definition.value?.contains("CREATE TABLE customers") == true)
        }
    }

    @Test func aTableIsRevealedAtAColumn() async throws {
        try await withWorkspace { vm, _ in
            let customers = try listed("customers", in: vm), key = SchemaObjectKey(customers)
            vm.reveal(key)
            #expect(vm.activeTabID == WorkspaceTab.tableID(of: customers))

            vm.reveal(key, column: "name")
            let state = try shown(vm)
            #expect(state.section == .overview && state.soughtColumn == "name")
            await state.waitUntilRead()
            #expect(state.columnGoal?.place == 1)

            // The same page, from another section and for another column.
            vm.showObject(customers, at: .definition)
            #expect(state.soughtColumn == nil)
            vm.reveal(key, column: "id")
            #expect(try shown(vm) === state && vm.tabs.count == 2)
            #expect(state.section == .overview && state.soughtColumn == "id")
            await state.waitUntilRead()

            vm.reveal(key, column: "gone")
            await state.waitUntilRead()
            #expect(state.soughtColumn == nil && state.message == nil && vm.quickActionError == nil)

            vm.reveal(SchemaObjectKey(database: nil, name: "nowhere", kind: "table"), column: "id")
            #expect(vm.quickActionError != nil && vm.tabs.count == 2)
        }
    }

    /// Billions of rows, made by the statement itself: a count of them does
    /// not end during a test.
    private static let endless =
        "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1000000000000) SELECT i FROM n"

    /// On the only connection the tab waits behind a statement. The window
    /// says so and can end the wait, which must not begin another one.
    @Test(arguments: ObjectTabState.Section.allCases)
    func aWaitForTheConnectionIsNamedAndCanBeStopped(_ section: ObjectTabState.Section) async throws {
        try await withWorkspace { vm, fixture in
            let gate = fixture.session.gate
            let hold = try #require(try await gate.enter(.statement, alone: true))
            defer { hold.leave() }
            vm.showObject(try listed("orders", in: vm), at: section)
            let state = try shown(vm)
            let deadline = ContinuousClock.now + hangLimit
            while gate.waiting == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
            #expect(gate.waiting != nil)

            gate.stopWaiting()
            while state.isReading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
            #expect(!state.isReading)
            #expect(gate.queuedCount == 0)
            #expect(state.failure != nil)
            #expect(!state.isGone)
        }
    }

    /// Nobody asked for it, so it ends by itself.
    @Test func aLongCountThatNobodyAskedForEnds() async throws {
        try await SQLiteGridFixture.with(Self.setup, namesFile: true) { fixture in
            let connections = ObjectConnections(
                reads: MetadataConnections(driverType: { _ in SQLiteDriver.self }), countLimit: .milliseconds(1), readLimit: .seconds(600)
            )
            try await fixture.behindTheGrid("CREATE VIEW endless AS " + Self.endless)
            let session = fixture.session
            await #expect(throws: ObjectReader.Refusal.countTookTooLong) {
                _ = try await within { try await connections.count(TableRef(name: "endless"), for: session) }
            }
            await connections.closeAll()
        }
    }

    /// The number passes through the connection for the count, which is given
    /// up at once.
    @Test func aCountThatWasGivenUpSaysHowFarItCame() async throws {
        try await SQLiteGridFixture.with(Self.setup, namesFile: true) { fixture in
            let total: Int64 = 2_000_000, session = fixture.session
            try await fixture.behindTheGrid(
                "CREATE TABLE big AS WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(total)) SELECT i FROM n"
            )
            var number: Int64?
            // The limit can pass before the count has begun, or after it, so
            // each try has another one.
            for limit in 1...60 where number == nil {
                let connections = ObjectConnections(
                    reads: MetadataConnections(driverType: { _ in SQLiteDriver.self }), countLimit: .milliseconds(limit), readLimit: .seconds(600)
                )
                let (passed, report) = AsyncStream<Int64>.makeStream()
                let stats = try? await RowCounting.$report.withValue({ if !$1 { report.yield($0) } }) {
                    try await connections.count(TableRef(name: "big"), for: session)
                }
                if stats == nil { number = try? await within(.milliseconds(200)) { await passed.first { _ in true } } }
                await connections.closeAll()
            }
            #expect((1..<total).contains(try #require(number)))
        }
    }

    /// What reads an object of the fixture's session.
    private func makeReader(_ connections: ObjectConnections, _ fixture: SQLiteGridFixture, isTransactionOpen: Bool = false) -> ObjectReader {
        ObjectReader(
            session: fixture.session, catalog: SchemaCatalog(session: fixture.session), connections: connections,
            isTransactionOpen: { isTransactionOpen }
        )
    }

    /// A server closes a connection that was idle for long, which only the
    /// next read finds out.
    @Test func aConnectionThatHasDiedIsOpenedAgain() async throws {
        try await withSideConnections { vm, fixture in
            let connections = vm.objectConnections, session = fixture.session
            let reader = makeReader(connections, fixture), ref = TableRef(name: "customers")
            _ = try await reader.detail(ref, .apart)
            try await connections.reads.connection(for: session).close()
            #expect(try await reader.detail(ref, .apart).columns.count == 2)
            #expect(try await reader.stats(ref, .apart).estimatedRowCount == 2)
        }
    }

    /// One that is gone without a word would let the first read wait for its
    /// whole limit, so it is asked before that.
    @Test func anIdleConnectionIsAskedWhetherItStillAnswers() async throws {
        try await SQLiteGridFixture.with(Self.setup, namesFile: true) { fixture in
            let connections = ObjectConnections(
                reads: MetadataConnections(driverType: { _ in SQLiteDriver.self }), checkAfter: .zero, checkLimit: .seconds(600),
                readLimit: .seconds(600)
            )
            let session = fixture.session
            _ = try await makeReader(connections, fixture).detail(TableRef(name: "customers"), .apart)
            let first = try await connections.reads.connection(for: session)
            #expect(try await connections.canRead(session))
            #expect(try await connections.reads.connection(for: session).id == first.id)

            _ = try await makeReader(connections, fixture).detail(TableRef(name: "customers"), .apart)
            await first.close()
            #expect(try await connections.canRead(session))
            #expect(try await connections.reads.connection(for: session).id != first.id)
            await connections.closeAll()
        }
    }

    /// Without another connection the person's own one is read, and not
    /// while a transaction is open there.
    @Test func aRefusedConnectionLeavesTheOnlyOne() async throws {
        try await SQLiteGridFixture.with(Self.setup, namesFile: true) { fixture in
            // Without a driver no connection can be opened.
            let connections = ObjectConnections(reads: MetadataConnections(driverType: { _ in nil }), readLimit: .seconds(600))
            let ref = TableRef(name: "customers")
            let canRead = try await connections.canRead(fixture.session)
            #expect(!canRead)
            let free = makeReader(connections, fixture)
            #expect(try await free.detail(ref, .apart).columns.count == 2)
            await #expect(throws: ObjectReader.Refusal.countsOnlyWhenAsked) { _ = try await free.stats(ref, .apart) }

            let busy = makeReader(connections, fixture, isTransactionOpen: true)
            await #expect(throws: ObjectReader.Refusal.transactionIsOpen) { _ = try await busy.detail(ref, .apart) }
            #expect(try await busy.detail(ref, .inTransaction).columns.count == 2)
            await connections.closeAll()
        }
    }

    /// The connection went with the SSH tunnel, also for a read that has not
    /// noticed yet.
    @Test func aLostConnectionIsNotUsedAgain() async throws {
        try await withSideConnections { vm, fixture in
            let connections = vm.objectConnections, session = fixture.session
            let first = try await connections.reads.connection(for: session)
            try await connections.read(for: session, in: nil) { _ in
                await connections.abandon(sessionID: session.id)
            }
            let second = try await connections.reads.connection(for: session)
            #expect(second.id != first.id)
        }
    }

    /// What was refused while the tunnel was down says nothing about the
    /// server.
    @Test func aRefusalFromBeforeTheReturnIsForgotten() async throws {
        try await SQLiteGridFixture.with(Self.setup, namesFile: true) { fixture in
            let isUp = OSAllocatedUnfairLock(initialState: false)
            let driver: @Sendable (DriverID) -> (any DatabaseDriver.Type)? = { _ in
                guard isUp.withLock({ $0 }) else { return nil }
                return SQLiteDriver.self
            }
            let connections = ObjectConnections(reads: MetadataConnections(driverType: driver), readLimit: .seconds(600))
            let beforeTheReturn = try await connections.canRead(fixture.session)
            isUp.withLock { $0 = true }
            let stillRefused = try await connections.canRead(fixture.session)
            #expect(!beforeTheReturn && !stillRefused)
            await connections.abandon(sessionID: fixture.session.id)
            let afterTheReturn = try await connections.canRead(fixture.session)
            #expect(afterTheReturn)
            await connections.closeAll()
        }
    }

    @Test func whatHasNoColumnsHasADefinitionAndWhatItUses() async throws {
        try await withWorkspace { vm, _ in
            let touch = try listed("touch", in: vm)
            vm.showObject(touch, at: .definition)
            let state = try shown(vm)
            await state.waitUntilRead()
            #expect(!state.hasRows)
            #expect(state.section == .definition)
            #expect(state.definition.value?.contains("CREATE TRIGGER touch") == true)

            vm.showObject(touch, at: .overview)
            await state.waitUntilRead()
            #expect(state.section == .overview)
            #expect(state.routines.value?.map(\.id.name) == ["touch"])
            #expect(state.stats.value == nil)
        }
    }

    /// From the page of a table, from the screen of all routines, and back.
    @Test func aRoutineIsOpenedAtItsPage() async throws {
        try await withWorkspace { vm, _ in
            let orders = try listed("orders", in: vm), touch = try listed("touch", in: vm)
            let id = RoutineID(kind: .trigger, name: "touch", database: touch.database, table: orders.ref)
            vm.showObject(orders, at: .overview)
            let table = try shown(vm)
            vm.perform(.showRoutine(id), on: table)
            let trigger = try shown(vm)
            #expect(trigger.object == touch && trigger.section == .overview && trigger.chosen == id)
            vm.perform(.showDetails(orders.ref), on: trigger)
            let back = try shown(vm)
            #expect(back === table)
            vm.openRoutine(id)
            let again = try shown(vm)
            #expect(again === trigger)
            // One tab stands for all of a name, and shows the one of the click.
            let other = RoutineID(kind: .trigger, name: "touch", database: touch.database, table: try listed("customers", in: vm).ref)
            vm.openRoutine(other)
            #expect(trigger.chosen == other)
            vm.showObject(touch, at: .overview)
            #expect(trigger.chosen == other)

            // The page of one that is not listed says so itself.
            vm.openRoutine(RoutineID(kind: .trigger, name: "dropped", database: touch.database, table: orders.ref))
            let dropped = try shown(vm)
            await dropped.waitUntilRead()
            #expect(dropped.object.name == "dropped" && dropped.isGone)
        }
    }

    /// The connection is not saved, so nothing is stored of it.
    @Test func withoutASavedConnectionTheReasonIsGiven() async throws {
        try await withWorkspace(profileID: nil) { vm, _ in
            vm.showObject(try listed("customers", in: vm), at: .overview)
            let state = try shown(vm)
            await state.readStored()
            guard case .notRead(let status)? = state.routinesUsing else {
                Issue.record("nothing says why")
                return
            }
            #expect(status.situation == .unsaved)
        }
    }

    /// Two databases, or two kinds of one name, are two objects, and none of
    /// them is the tab with the rows.
    @Test func eachObjectHasATabOfItsOwn() {
        let objects = [
            ObjectSamples.object("orders", schema: "dbo", catalog: "one"), ObjectSamples.object("orders", schema: "dbo", catalog: "two"),
            ObjectSamples.object("orders", schema: "sales", catalog: "one"),
            ObjectSamples.object("orders", .function, schema: "dbo", catalog: "one"),
        ]
        let ids = objects.map { WorkspaceTab.objectID(of: $0) }
        #expect(Set(ids).count == 4)
        #expect(Set(ids).isDisjoint(with: objects.map { WorkspaceTab.tableID(of: $0) }))
    }

    @Test func nothingOpensWithoutAConnection() throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.showObject(ObjectSamples.object(), at: .overview)
        #expect(vm.tabs.isEmpty)
        #expect(vm.showDDL == nil)
        #expect(vm.quickInfo == nil)
    }

    // MARK: What leads on

    /// The key spells the table `Customers`, and the driver names it as it was
    /// created.
    @Test func aForeignKeyLeadsToTheTabOfTheOtherTable() async throws {
        try await withWorkspace { vm, _ in
            vm.showObject(try listed("orders", in: vm), at: .overview)
            let orders = try shown(vm)
            await orders.waitUntilRead()
            let key = try #require(orders.keys.value?.outgoing.first)
            #expect(key.onDelete == .cascade)

            vm.perform(.showDetails(key.target), on: orders)
            let customers = try shown(vm)
            #expect(customers.object.name == "customers")
            await customers.waitUntilRead()
            let back = try #require(customers.keys.value?.incoming.first)

            vm.perform(.showDetails(back.source), on: customers)
            #expect(try shown(vm) === orders)
            #expect(vm.tabs.count == 2)

            vm.perform(.openData(key.target), on: orders)
            guard case .table(let rows)? = vm.activeTab else { throw DriverError.notConnected }
            #expect(rows.object.name == "customers")
        }
    }

    /// What is opened from a window of its own comes to that window, unless
    /// the main window shows it already.
    @Test func aWindowOfItsOwnKeepsWhatIsOpenedFromIt() async throws {
        try await withWorkspace { vm, _ in
            vm.showObject(try listed("names", in: vm), at: .definition)
            let names = vm.activeTabID
            vm.showObject(try listed("orders", in: vm), at: .overview)
            let orders = try shown(vm), id = WorkspaceTab.object(orders).id
            vm.detachTab(id)
            var windows: [String] = []
            vm.showDetachedTab = { windows.append($0) }

            let customers = try listed("customers", in: vm)
            vm.open(from: id) { vm.perform(.showDetails(customers.ref), on: orders) }
            vm.open(from: id) { vm.perform(.openData(customers.ref), on: orders) }
            let opened = [WorkspaceTab.objectID(of: customers), WorkspaceTab.tableID(of: customers)]
            #expect(windows == opened)
            #expect(vm.detachedTabIDs == Set(opened + [id]))
            #expect(vm.activeTabID == names)

            vm.newEditorTab(text: "SELECT 1")
            let view = try listed("names", in: vm)
            vm.open(from: id) { vm.showObject(view, at: .definition) }
            #expect(vm.activeTabID == names)
            #expect(windows.count == 2)

            // From the main window, a tab with a window of its own is shown
            // in that one.
            vm.open(from: try #require(names)) { vm.select(customers) }
            #expect(windows == opened + [opened[1]])
        }
    }

    /// Without the columns there is nothing to edit, and the click must not
    /// end in silence.
    @Test func editTableSaysWhyItCannotOpen() async throws {
        try await withWorkspace { vm, _ in
            let orders = try listed("orders", in: vm)
            vm.showObject(orders, at: .overview)
            let state = try shown(vm), tabs = vm.tabs.count
            await state.waitUntilRead()
            vm.catalog = nil
            vm.perform(.editTable, on: state)
            let deadline = ContinuousClock.now + hangLimit
            while state.message == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
            #expect(state.message?.hasPrefix("The columns of “orders” could not be read: ") == true)
            #expect(vm.tabs.count == tabs)

            #expect(vm.quickActionError == nil)
            await vm.editTable(orders)
            #expect(vm.quickActionError?.hasPrefix("The columns of “orders” could not be read: ") == true)
        }
    }

    @Test func theDefinitionOpensInAQueryTab() async throws {
        try await withWorkspace { vm, _ in
            vm.showObject(try listed("names", in: vm), at: .definition)
            let state = try shown(vm)
            await state.waitUntilRead()
            vm.perform(.openDefinitionInQueryTab, on: state)
            guard case .editor(let document)? = vm.activeTab else { throw DriverError.notConnected }
            #expect(document.title == "names")
            #expect(document.text == state.definition.value)
        }
    }

    /// The menu acts on the tab in front, and on the sidebar when that is no
    /// object.
    @Test func theMenuFindsTheObjectAtHand() async throws {
        try await withWorkspace { vm, _ in
            let customers = try listed("customers", in: vm), trigger = try listed("touch", in: vm)
            #expect(vm.objectTarget == nil)
            vm.selectedObjectIDs = [trigger.id]
            #expect(vm.objectTarget == trigger)
            #expect(vm.showDDL != nil)
            #expect(vm.quickInfo != nil)

            vm.select(customers)
            #expect(vm.objectTarget == customers)
            let showInfo = try #require(vm.quickInfo)
            showInfo()
            #expect(try shown(vm).section == .overview)
            let showDefinition = try #require(vm.showDDL)
            showDefinition()
            #expect(try shown(vm).section == .definition)
            #expect(vm.tabs.count == 2)

            vm.newEditorTab(text: "SELECT 1")
            vm.selectedObjectIDs = [customers.id, trigger.id]
            #expect(vm.objectTarget == nil)
        }
    }

    // MARK: Changes and the end

    @Test func aChangeOfTheSchemaReachesTheOpenTab() async throws {
        try await withWorkspace { vm, fixture in
            vm.showObject(try listed("customers", in: vm), at: .overview)
            let state = try shown(vm)
            await state.waitUntilRead()

            try await fixture.behindTheGrid("ALTER TABLE customers ADD COLUMN email TEXT")
            try await vm.refreshObjects()
            state.readIfNeeded()
            await state.waitUntilRead()
            #expect(state.detail.value?.columns.map(\.name) == ["id", "name", "email"])

            try await fixture.behindTheGrid("DROP TABLE customers")
            state.read()
            await state.waitUntilRead()
            #expect(state.isGone)
            #expect(state.detail.value?.columns.count == 3)
        }
    }

    /// The table is dropped in a transaction that is still open, and comes
    /// back with the rollback.
    @Test func aDropInAnOpenTransactionIsNotAskedAbout() async throws {
        try await withSideConnections { vm, fixture in
            vm.showObject(try listed("orders", in: vm), at: .overview)
            let state = try shown(vm)
            await state.waitUntilRead()
            #expect(state.stats.value?.estimatedRowCount == 0)

            vm.transaction.autoCommit = false
            #expect(await vm.transaction.beginIfNeeded(session: fixture.session))
            try await run("INSERT INTO customers (name) VALUES ('Chi')", in: fixture)
            try await run("DROP TABLE orders", in: fixture)
            try await vm.refreshObjects(harvestReason: .ownDDL)
            state.readIfNeeded()
            #expect(state.isGone)
            #expect(!state.isReading)
            #expect(state.detail.value?.columns.count == 2)

            #expect(await vm.transaction.rollback(session: fixture.session))
            try await vm.refreshObjects(harvestReason: .ownDDL)
            state.readIfNeeded()
            await state.waitUntilRead()
            #expect(!state.isGone)
            #expect(state.failure == nil)
        }
    }

    /// What the transaction changed is seen on its own connection only, and
    /// read there only when somebody asks for it.
    @Test func aChangeInAnOpenTransactionIsReadOnRequest() async throws {
        try await withSideConnections { vm, fixture in
            vm.showObject(try listed("customers", in: vm), at: .overview)
            let state = try shown(vm)
            await state.waitUntilRead()

            vm.transaction.autoCommit = false
            #expect(await vm.transaction.beginIfNeeded(session: fixture.session))
            try await run("ALTER TABLE customers ADD COLUMN email TEXT", in: fixture)
            try await vm.refreshObjects(harvestReason: .ownDDL)
            state.readIfNeeded()
            #expect(state.waiting == .changed)
            #expect(state.detail.value?.columns.count == 2)

            state.read()
            await state.waitUntilRead()
            #expect(state.detail.value?.columns.map(\.name) == ["id", "name", "email"])
            #expect(state.includesOpenChanges == true)
            #expect(vm.transaction.isActive)

            #expect(await vm.transaction.rollback(session: fixture.session))
            state.readIfNeeded()
            await state.waitUntilRead()
            #expect(state.detail.value?.columns.count == 2)
        }
    }

    /// The tab is opened after the change, so no new list of the schema tells
    /// it about that.
    @Test func aCommittedChangeFromBeforeTheTabIsRead() async throws {
        try await withSideConnections { vm, fixture in
            vm.transaction.autoCommit = false
            #expect(await vm.transaction.beginIfNeeded(session: fixture.session))
            try await run("ALTER TABLE customers ADD COLUMN email TEXT", in: fixture)
            vm.showObject(try listed("customers", in: vm), at: .overview)
            let state = try shown(vm)
            await state.waitUntilRead()
            #expect(state.detail.value?.columns.count == 2)
            #expect(state.includesOpenChanges == false)

            #expect(await vm.transaction.commit(session: fixture.session))
            state.readIfNeeded()
            await state.waitUntilRead()
            #expect(state.detail.value?.columns.map(\.name) == ["id", "name", "email"])
        }
    }

    /// The list of another database, or one that never had the object, does
    /// not say that it is gone.
    @Test func onlyAnObjectThatWasListedCanBeGone() async throws {
        try await withWorkspace { vm, _ in
            let hidden = SchemaObject(kind: .table, name: "hidden")
            vm.showObject(hidden, at: .definition)
            let state = try shown(vm)
            await state.waitUntilRead()
            vm.tellObjectTabs(listedBefore: [])
            let revision = state.revision
            vm.tellObjectTabs(listedBefore: Set(vm.objects))
            #expect(state.revision == revision + 1)
            vm.tellObjectTabs(listedBefore: [hidden])
            #expect(state.isGone)
        }
    }

    @Test func theTabEndsWithTheConnection() async throws {
        try await withWorkspace { vm, _ in
            vm.showObject(try listed("customers", in: vm), at: .overview)
            let state = try shown(vm)
            vm.disconnect()
            #expect(vm.tabs.isEmpty)
            #expect(!state.isReading)
        }
    }

    @Test func theAssistantAndTheLogKnowTheTab() async throws {
        let path = NSTemporaryDirectory() + "berry-object-tabs-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }
        try await SQLiteGridFixture.with(Self.setup) { fixture in
            let vm = try WorkspaceViewModel(storePath: path)
            vm.session = fixture.session
            vm.catalog = SchemaCatalog(session: fixture.session)
            vm.showObject(ObjectSamples.object("customers", schema: nil), at: .overview)
            #expect(vm.openTabsSnapshot()?.panes.map(\.kind) == ["object"])
            #expect(vm.unsavedWork(before: .closingTabs).items.isEmpty)
            vm.closeTab(id: try #require(vm.activeTabID))
            let actions = try BerryStore(path: path).recentWorkspaceActions(profileID: nil)
            #expect(Set(actions.map(\.kind)) == ["tab_opened", "tab_closed"])
            #expect(actions.allSatisfy { $0.description.contains("customers – Details") })
        }
    }
}

/// Find and the menu commands over a definition, which can only be read.
@MainActor
@Suite("Definition in the editor's text view", .serialized)
struct ReadOnlyEditorTests {
    private func open(isEditable: Bool) throws -> (window: NSWindow, editor: NumberedEditorView) {
        let view = SQLEditorTextView(
            text: .constant("CREATE TABLE orders (id integer);"), onCursorMove: { _ in }, onRunCurrent: { _ in }, onRunAll: {},
            isEditable: isEditable
        )
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.contentView?.layoutSubtreeIfNeeded()
        return (window, try #require(PaneKeyboard.editor(in: window)))
    }

    @Test(arguments: [true, false])
    func replaceIsOfferedOnlyWhereTheTextCanChange(_ isEditable: Bool) throws {
        let (window, editor) = try open(isEditable: isEditable)
        defer { window.contentView = nil }
        #expect(editor.textView.isEditable == isEditable)
        editor.lastFind = LastFind()
        EditorCommand.replace.send(in: window)
        let bar = try #require(editor.finder?.bar)
        #expect(bar.isReplacing == isEditable)
        #expect(bar.disclosure.isHidden == !isEditable)
    }

    /// ⌘C stays the copy of the selected text.
    @Test func theTextCanBeSelected() throws {
        let (window, editor) = try open(isEditable: false)
        defer { window.contentView = nil }
        #expect(editor.textView.isSelectable)
        #expect(!editor.gutter.isHidden)
    }
}
