import BerryCredentials
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import BerryStore
import Foundation
import Observation
import Synchronization
import Testing

@testable import BerryCore
@testable import BerryGraph
@testable import BerryUI

/// SQLite for the connections of the routines. It counts them by the name of
/// the saved connection, and holds or refuses the next ones when a test asks
/// for it.
private struct WatchedSQLite: DatabaseDriver {
    static let id = SQLiteDriver.id
    static let displayName = SQLiteDriver.displayName
    static let capabilities = SQLiteDriver.capabilities
    static let dialect = SQLiteDriver.dialect

    private struct Watched {
        var opened: [ConnectionConfig] = []
        var held: HeldStatement?
        var isRefused = false
    }

    private static let connections = Mutex<[String: Watched]>([:])

    static func opened(for name: String) -> [ConnectionConfig] { connections.withLock { $0[name]?.opened ?? [] } }

    static func hold(_ name: String) -> HeldStatement {
        let held = HeldStatement()
        connections.withLock { $0[name, default: Watched()].held = held }
        return held
    }

    static func refuse(_ name: String, _ isRefused: Bool = true) {
        connections.withLock { $0[name, default: Watched()].isRefused = isRefused }
    }

    static func pool() -> MetadataConnections {
        MetadataConnections(isReadOnly: true, stopsAfterFailure: true, driverType: { _ in WatchedSQLite.self })
    }

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        let watched = Self.connections.withLock { all -> Watched in
            all[config.name, default: Watched()].opened.append(config)
            return all[config.name, default: Watched()]
        }
        await watched.held?.hold("connect")
        if watched.isRefused { throw DriverError.connectionFailed("Access denied for user") }
        return try await SQLiteDriver().connect(config)
    }
}

/// How far the window says that a refresh is.
@MainActor
private final class RefreshSteps {
    private(set) var seen: [RoutineCatalog.Step] = []

    func watch(_ vm: WorkspaceViewModel) {
        withObservationTracking {
            _ = vm.routineRefresh?.step
        } onChange: {
            Task { @MainActor in
                if let step = vm.routineRefresh?.step { self.seen.append(step) }
                self.watch(vm)
            }
        }
    }
}

/// The routines of the open connection, read from a real SQLite file.
/// Serialized: it registers `SQLiteDriver` in the shared `DriverRegistry`.
@MainActor
@Suite("Routines in a window", .serialized)
struct WorkspaceRoutinesTests {
    private static let tables = """
        CREATE TABLE orders (id INTEGER PRIMARY KEY, total INTEGER);
        CREATE TABLE audit_log (id INTEGER PRIMARY KEY, order_id INTEGER);
        """

    private static func trigger(_ name: String) -> String {
        "CREATE TRIGGER \(name) AFTER INSERT ON orders BEGIN INSERT INTO audit_log (order_id) VALUES (NEW.id); END;"
    }

    private func exec(_ sql: String, on connection: any DriverConnection) async throws {
        for try await _ in connection.execute(sql) {}
    }

    /// A saved connection to a new file with two tables and a trigger.
    private func makeProfile(envColor: String? = nil) async throws -> ConnectionProfile {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berry-routines-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        let profile = ConnectionProfile(driverID: "sqlite", name: "shop \(UUID().uuidString)", envColor: envColor, filePath: path)
        let connection = try await SQLiteDriver().connect(ConnectionConfig(driver: .sqlite, name: profile.name, filePath: path))
        try await exec(Self.tables + Self.trigger("log_insert"), on: connection)
        await connection.close()
        return profile
    }

    private func window(on store: TemporaryStoreFile, saving profiles: ConnectionProfile...) throws -> WorkspaceViewModel {
        let vm = try WorkspaceViewModel(storePath: store.path)
        vm.routineConnections = WatchedSQLite.pool()
        for profile in profiles { vm.save(profile: profile, secrets: ConnectionSecrets()) }
        return vm
    }

    private func state(_ vm: WorkspaceViewModel, _ profile: ConnectionProfile) throws -> SchemaGraphStateRecord? {
        try #require(vm.store).schemaGraphState(profileID: profile.id)
    }

    /// Waits until the routines were read since `date`, and for what follows
    /// from it in the window.
    private func untilRead(_ vm: WorkspaceViewModel, _ profile: ConnectionProfile, since date: Date? = nil) async throws {
        let store = try #require(vm.store), id = profile.id
        try await until {
            guard let read = try? store.schemaGraphState(profileID: id)?.routinesCheckedAt else { return false }
            return read > (date ?? .distantPast)
        }
        await vm.untilRoutinesAreRead()
    }

    // MARK: When they are read

    @Test func connectingReadsRoutinesAfterTheTables() async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile()
        defer { store.remove() }
        let vm = try window(on: store, saving: profile), gate = vm.passGate, tables = try #require(vm.harvestCoordinator)
        try await gate.enter(profileID: profile.id)
        await vm.connect(profile: profile)
        try await until { await !tables.isIdle(profileID: profile.id) }
        // The list on screen waits for neither.
        #expect(Set(vm.objects.filter { $0.kind == .table }.map(\.name)) == ["audit_log", "orders"])
        #expect(vm.routineReadings.isEmpty && WatchedSQLite.opened(for: profile.name).isEmpty)

        await gate.leave(profileID: profile.id)
        try await untilRead(vm, profile)
        #expect(WatchedSQLite.opened(for: profile.name).map(\.isReadOnly) == [true])
        #expect(vm.routineOutcome == .read(isComplete: true))
        let catalog = try #require(try await vm.storedRoutines())
        #expect(catalog.routines.map(\.id.name) == ["log_insert"])
        #expect(catalog.using(TableRef(name: "audit_log")).writes.map(\.id.name) == ["log_insert"])

        // Another pass over the tables within the hour sends nothing more.
        await vm.harvestGraphNow()
        await vm.untilRoutinesAreRead()
        #expect(WatchedSQLite.opened(for: profile.name).count == 1)
        #expect(vm.routineOutcome == .read(isComplete: true))
        vm.disconnect()
        #expect(vm.routineOutcome == nil)
    }

    @Test func theRefreshButtonReadsAllTexts() async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile()
        defer { store.remove() }
        let vm = try window(on: store, saving: profile)
        await vm.connect(profile: profile)
        try await untilRead(vm, profile)
        let first = try #require(try state(vm, profile)), checked = try #require(first.routinesCheckedAt)
        let full = try #require(first.routinesReadInFullAt)

        // A statement of this window asks for what is new alone.
        try await exec(Self.trigger("log_again"), on: try #require(vm.session).connection)
        try await vm.refreshObjects(harvestReason: .ownDDL)
        try await untilRead(vm, profile, since: checked)
        let second = try #require(try state(vm, profile))
        #expect(second.routinesReadInFullAt == full)
        #expect(try await vm.storedRoutines()?.routines.map(\.id.name).sorted() == ["log_again", "log_insert"])

        vm.refreshSchema()
        try await untilRead(vm, profile, since: second.routinesCheckedAt)
        let last = try #require(try state(vm, profile)?.routinesReadInFullAt)
        #expect(last > full)
        vm.disconnect()
    }

    /// However lately the others were read.
    @Test func newlyChosenSchemasAreAskedForTheirRoutines() async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile()
        defer { store.remove() }
        let vm = try window(on: store, saving: profile)
        await vm.connect(profile: profile)
        try await untilRead(vm, profile)
        let checked = try #require(try state(vm, profile)?.routinesCheckedAt)
        let scope = try #require(vm.schemaScopeModel(profileID: profile.id))
        await scope.load()
        #expect(await scope.save())
        try await untilRead(vm, profile, since: checked)
        #expect(WatchedSQLite.opened(for: profile.name).count == 2)
        vm.disconnect()
    }

    // MARK: Where nothing is asked

    @Test func productionReadsNoRoutines() async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile(envColor: "production")
        defer { store.remove() }
        let vm = try window(on: store, saving: profile)
        await vm.connect(profile: profile)
        await vm.refreshSchemaAndWait()
        for reason in [RoutineReadingReason.opened, .changed, .asked] { vm.readRoutines(reason) }
        #expect(vm.routineReadings.isEmpty && vm.routineOutcome == nil)
        #expect(await vm.readRoutineDetails(of: nil) == .notNeeded)
        #expect(WatchedSQLite.opened(for: profile.name).isEmpty)
        #expect(try state(vm, profile)?.routinesCheckedAt == nil)
        vm.disconnect()
    }

    @Test func aConnectionThatBecomesProductionIsReadNoFurther() async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile()
        defer { store.remove() }
        let held = WatchedSQLite.hold(profile.name)
        defer { held.release() }
        let vm = try window(on: store, saving: profile)
        await vm.connect(profile: profile)
        try await until { !WatchedSQLite.opened(for: profile.name).isEmpty }
        let reading = try #require(vm.routineReadings.values.first)

        var marked = profile
        marked.environment = .production
        vm.save(profile: marked, secrets: ConnectionSecrets())
        #expect(vm.isSchemaReadOff)
        #expect(await reading.value == .cancelled)
        vm.readRoutines(.asked)
        #expect(vm.routineReadings.isEmpty)
        vm.disconnect()
    }

    /// Nothing is stored of a connection that is not saved.
    @Test func aConnectionThatIsNotSavedReadsNoRoutines() async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile()
        defer { store.remove() }
        let vm = try window(on: store)
        await vm.openSQLiteFile(at: URL(fileURLWithPath: try #require(profile.filePath)))
        #expect(vm.session != nil && vm.schemaProfileID == nil)
        vm.readRoutines(.asked)
        #expect(vm.routineReadings.isEmpty)
        vm.disconnect()
    }

    @Test func aKindOfDatabaseWithoutRoutinesIsNotAsked() async throws {
        let store = TemporaryStoreFile(), server = StubDatabaseServer()
        defer { store.remove() }
        let vm = try server.window(on: store.path)
        vm.routineConnections = WatchedSQLite.pool()
        vm.save(profile: server.profile, secrets: ConnectionSecrets())
        let profile = try #require(vm.profiles.first)
        await vm.connect(profile: profile)
        #expect(vm.session != nil)
        vm.intelligenceEntitled = true
        vm.readRoutines(.asked)
        #expect(await vm.routineReadings.values.first?.value == .notNeeded)
        #expect(WatchedSQLite.opened(for: profile.name).isEmpty && vm.routineOutcome == nil)
        vm.disconnect()
    }

    // MARK: Beside everything else

    @Test func aReadingThatHangsHoldsUpNothing() async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile()
        defer { store.remove() }
        let held = WatchedSQLite.hold(profile.name)
        defer { held.release() }
        let vm = try window(on: store, saving: profile)
        await vm.connect(profile: profile)
        try await until { !WatchedSQLite.opened(for: profile.name).isEmpty }

        try await exec("CREATE TABLE invoices (id INTEGER PRIMARY KEY)", on: try #require(vm.session).connection)
        await vm.refreshSchemaAndWait()
        #expect(vm.objects.contains { $0.name == "invoices" })
        #expect(vm.schemaStatus.objectCount == 3)
        #expect(!vm.routineReadings.isEmpty)

        held.release()
        try await untilRead(vm, profile)
        vm.disconnect()
    }

    @Test func aReadingOvertakenByAnotherConnectionLeavesNothingThere() async throws {
        let store = TemporaryStoreFile(), first = try await makeProfile(), second = try await makeProfile()
        defer { store.remove() }
        let held = WatchedSQLite.hold(first.name)
        defer { held.release() }
        let vm = try window(on: store, saving: first, second)
        await vm.connect(profile: first)
        try await until { !WatchedSQLite.opened(for: first.name).isEmpty }
        let overtaken = try #require(vm.routineReadings.values.first)
        vm.showRoutines(at: TableRef(name: "orders"))

        await vm.connect(profile: second)
        #expect(await overtaken.value == .cancelled)
        #expect(vm.routinesTable == nil)
        try await untilRead(vm, second)
        held.release()
        #expect(vm.routineOutcome == .read(isComplete: true))
        #expect(try state(vm, first)?.routinesCheckedAt == nil)
        #expect(try await vm.storedRoutines()?.routines.count == 1)
        vm.disconnect()
    }

    @Test func stoppingTheDetailsEndsTheirReading() async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile()
        defer { store.remove() }
        let vm = try window(on: store, saving: profile)
        await vm.connect(profile: profile)
        try await untilRead(vm, profile)
        let held = WatchedSQLite.hold(profile.name)
        defer { held.release() }
        let details = Task { await vm.readRoutineDetails(of: nil) }
        try await until { WatchedSQLite.opened(for: profile.name).count == 2 }
        details.cancel()
        #expect(await details.value == .cancelled)
        // That is no news about the list.
        #expect(vm.routineReadings.isEmpty && vm.routineOutcome == .read(isComplete: true))
        vm.disconnect()
    }

    // MARK: A connection that is refused

    /// A server can lock an account after a few sign-ins that it refused.
    @Test func aRefusedConnectionIsNotTriedAgainByItself() async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile()
        defer { store.remove() }
        let held = WatchedSQLite.hold(profile.name)
        defer { held.release() }
        WatchedSQLite.refuse(profile.name)
        let vm = try window(on: store, saving: profile)
        await vm.connect(profile: profile)
        try await until { !WatchedSQLite.opened(for: profile.name).isEmpty }
        // These have their turn right after the first one.
        for _ in 0..<2 { vm.readRoutines(.changed) }
        held.release()
        await vm.untilRoutinesAreRead()
        #expect(vm.routineOutcome == .noConnection)
        for _ in 0..<3 {
            await vm.refreshSchemaAndWait(harvestReason: .ownDDL)
            await vm.untilRoutinesAreRead()
        }
        #expect(WatchedSQLite.opened(for: profile.name).count == 1)

        // The button tries once more.
        await vm.refreshSchemaAndWait()
        await vm.untilRoutinesAreRead()
        await vm.refreshSchemaAndWait(harvestReason: .ownDDL)
        await vm.untilRoutinesAreRead()
        #expect(WatchedSQLite.opened(for: profile.name).count == 2)

        // So does another session.
        vm.disconnect()
        await vm.connect(profile: profile)
        await vm.harvestGraphNow()
        await vm.untilRoutinesAreRead()
        #expect(vm.routineOutcome == .noConnection)
        #expect(WatchedSQLite.opened(for: profile.name).count == 3)
        vm.disconnect()
    }

    /// Each window has a session of its own, and the server counts the sign-ins
    /// of all.
    @Test func aRefusedConnectionIsNotTriedByAnotherWindow() async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile()
        defer { store.remove() }
        let vm = try window(on: store, saving: profile)
        await vm.connect(profile: profile)
        try await untilRead(vm, profile)
        let other = try window(on: store)
        await other.connect(profile: try #require(other.profiles.first))
        await other.harvestGraphNow()
        await other.untilRoutinesAreRead()

        WatchedSQLite.refuse(profile.name)
        for window in [vm, other] {
            await window.refreshSchemaAndWait(harvestReason: .ownDDL)
            await window.untilRoutinesAreRead()
            #expect(window.routineOutcome == .noConnection)
            #expect(await window.readRoutineDetails(of: nil) == .noConnection)
        }
        #expect(WatchedSQLite.opened(for: profile.name).count == 2)

        // Read by one of them, the routines are there for both.
        WatchedSQLite.refuse(profile.name, false)
        await vm.refreshSchemaAndWait()
        await vm.untilRoutinesAreRead()
        #expect(vm.routineOutcome == .read(isComplete: true) && other.routineOutcome == .read(isComplete: true))
        vm.disconnect()
        other.disconnect()
    }

    // MARK: What a reading changes

    @Test func windowsOnOneConnectionShareWhatWasRead() async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile()
        defer { store.remove() }
        let vm = try window(on: store, saving: profile)
        await vm.connect(profile: profile)
        try await untilRead(vm, profile)
        let other = try window(on: store)
        #expect(other.routineHarvest === vm.routineHarvest)
        await other.connect(profile: try #require(other.profiles.first))
        await other.harvestGraphNow()
        await other.untilRoutinesAreRead()
        guard case .unchanged(let since)? = other.schemaCheck else {
            Issue.record("nothing changed since the check of the first window: \(String(describing: other.schemaCheck))")
            return
        }
        #expect(other.isSchemaCheckWithoutRoutines)
        #expect(try await other.storedRoutines()?.routines.count == 1)
        #expect(WatchedSQLite.opened(for: profile.name).count == 1)

        let checked = try state(vm, profile)?.routinesCheckedAt, revision = other.routinesRevision
        try await exec(Self.trigger("log_again"), on: try #require(vm.session).connection)
        try await vm.refreshObjects(harvestReason: .ownDDL)
        try await untilRead(vm, profile, since: checked)
        #expect(other.routinesRevision > revision)
        #expect(try await other.storedRoutines()?.routines.count == 2)
        // The other window counts it too, by the check before its own session.
        let changeID = try #require(try await other.timelineSnapshots().first?.id)
        #expect(other.schemaCheck == .changed(count: 1, since: since, firstChangeID: changeID))
        #expect(!other.isSchemaCheckWithoutRoutines)

        // A window that closes ends its own readings alone.
        let held = WatchedSQLite.hold(profile.name)
        defer { held.release() }
        vm.readRoutines(.asked)
        let reading = try #require(vm.routineReadings.values.first)
        try await until { WatchedSQLite.opened(for: profile.name).count == 3 }
        other.closeWorkspace()
        await other.closingGraphWork?.value
        held.release()
        #expect(await reading.value == .read(isComplete: true))
        vm.disconnect()
    }

    @Test func storedRoutinesAreReadOnceForEachReading() async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile()
        defer { store.remove() }
        let vm = try window(on: store, saving: profile)
        #expect(try await vm.storedRoutines() == nil)
        await vm.connect(profile: profile)
        try await untilRead(vm, profile)
        _ = try await vm.storedRoutines()
        let first = try #require(vm.routineLoad)
        _ = try await vm.storedRoutines()
        #expect(vm.routineLoad?.task == first.task)

        vm.readRoutines(.asked)
        await vm.untilRoutinesAreRead()
        _ = try await vm.storedRoutines()
        #expect(vm.routineLoad?.key != first.key)
        vm.disconnect()
        #expect(vm.routineLoad == nil)
    }

    /// The connection was opened with the setting as it was before.
    @Test func turningTextsOffCountsForTheOpenConnection() async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile()
        defer { store.remove() }
        let vm = try window(on: store, saving: profile)
        await vm.connect(profile: profile)
        try await untilRead(vm, profile)
        let id = try #require(try await vm.storedRoutines()?.routines.first?.id), reader = RoutineReader(store: try #require(vm.store))
        #expect(try reader.text(profileID: profile.id, of: id)?.text?.contains("audit_log") == true)

        var edited = profile
        edited.keepsRoutineTexts = false
        vm.save(profile: edited, secrets: ConnectionSecrets())
        vm.readRoutines(.asked)
        await vm.untilRoutinesAreRead()
        #expect(try reader.text(profileID: profile.id, of: id)?.text == nil)
        // What was found in the text stays known.
        #expect(try await vm.storedRoutines()?.using(TableRef(name: "audit_log")).writes.count == 1)
        vm.disconnect()
    }

    /// The store has none of the texts any more, also after the setting is
    /// back, and what was loaded before says that all are there.
    @Test func turningTextsOffAndOnAgainForgetsWhatWasLoaded() async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile()
        defer { store.remove() }
        let vm = try window(on: store, saving: profile)
        await vm.connect(profile: profile)
        try await untilRead(vm, profile)
        let model = vm.routinesModel, before = vm.routinesKey
        await model.load(before)
        model.typed = "audit_log"
        await model.arranging?.value
        await model.searching?.value
        #expect(model.hits.count == 1 && model.passingTexts == 1)

        var edited = profile
        edited.keepsRoutineTexts = false
        vm.save(profile: edited, secrets: ConnectionSecrets())
        // The tab loads nothing while another one is in front.
        #expect(model.hits.isEmpty)
        vm.save(profile: profile, secrets: ConnectionSecrets())
        #expect(vm.openProfile?.keepsRoutineTexts == true && vm.routinesKey != before)
        #expect(try await vm.storedRoutines()?.routines.map(\.entry.gap) == [.notKept])
        await model.load(vm.routinesKey)
        await model.arranging?.value
        await model.searching?.value
        #expect(model.passingTexts == 0 && model.hits.isEmpty)
        vm.disconnect()
    }

    @Test func aRefreshSaysHowFarItIsAndCanBeStopped() async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile()
        defer { store.remove() }
        let vm = try window(on: store, saving: profile)
        await vm.connect(profile: profile)
        try await untilRead(vm, profile)
        let steps = RefreshSteps()
        steps.watch(vm)
        vm.readRoutines(.asked)
        #expect(vm.routineRefresh?.id != nil)
        await vm.untilRoutinesAreRead()
        #expect(vm.routineRefresh?.id == nil && !steps.seen.isEmpty)

        let held = WatchedSQLite.hold(profile.name)
        defer { held.release() }
        vm.readRoutines(.asked)
        let refresh = try #require(vm.routineRefresh), reading = try #require(vm.routineReadings[refresh.id])
        try await until { WatchedSQLite.opened(for: profile.name).count == 3 }
        vm.stopRoutineRefresh()
        #expect(await reading.value == .cancelled)
        #expect(vm.routineRefresh?.id == nil && vm.routineReadings.isEmpty)

        // Nobody waits for one that begins by itself.
        vm.readRoutines(.changed)
        #expect(vm.routineRefresh?.id == nil)
        vm.disconnect()
    }

    // MARK: Closing

    fileprivate enum Ending: CaseIterable { case disconnect, closeWindow, quit }

    @Test(arguments: Ending.allCases)
    fileprivate func closingAWindowClosesItsRoutineConnection(ending: Ending) async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile()
        defer { store.remove() }
        let vm = try window(on: store, saving: profile)
        await vm.connect(profile: profile)
        try await untilRead(vm, profile)
        let session = try #require(vm.session), connections = vm.routineConnections
        let connection = try await connections.connection(for: session)
        #expect(await connections.cachedSessionCount == 1)

        switch ending {
        case .disconnect:
            vm.disconnect()
            await vm.closingGraphWork?.value
        case .closeWindow:
            vm.closeWorkspace()
            await vm.closingGraphWork?.value
        case .quit:
            await WorkspaceViewModel.closeMetadataConnections(of: [vm])
        }
        #expect(await connections.cachedSessionCount == 0)
        #expect(await connection.ping() == false)
        await #expect(throws: CancellationError.self) { _ = try await connections.connection(for: session) }
        if ending == .closeWindow { #expect(await vm.readRoutineDetails(of: nil) == .notNeeded) }
        vm.disconnect()
    }

    /// Before the server has answered, and before anything else of the window
    /// or of another one is closed.
    @Test(arguments: Ending.allCases)
    fileprivate func whatClosesAWindowStopsItsReading(ending: Ending) async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile()
        defer { store.remove() }
        let held = WatchedSQLite.hold(profile.name), closing = HeldStatement()
        defer {
            held.release()
            closing.release()
        }
        let vm = try window(on: store, saving: profile), closed = try window(on: store)
        await vm.connect(profile: profile)
        try await until { !WatchedSQLite.opened(for: profile.name).isEmpty }
        let session = try #require(vm.session), connections = vm.routineConnections
        let reading = try #require(vm.routineReadings.values.first)

        var quit: Task<Void, Never>?
        switch ending {
        case .disconnect: vm.disconnect()
        case .closeWindow: vm.closeWorkspace()
        case .quit:
            // Quitting waits for a window that is still closing.
            closed.beforeClosingConnections = { await closing.hold("close") }
            closed.closeWorkspace()
            quit = Task { await WorkspaceViewModel.closeMetadataConnections(of: [vm]) }
        }
        #expect(await reading.value == .cancelled)
        closing.release()
        await quit?.value
        await vm.closingGraphWork?.value
        // Nothing opens another one for it, though it never had one.
        await #expect(throws: CancellationError.self) { _ = try await connections.connection(for: session) }
        #expect(WatchedSQLite.opened(for: profile.name).count == 1)
        vm.disconnect()
    }

    // MARK: The pages of objects

    @Test func thePagesShowWhatIsStored() async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile()
        defer { store.remove() }
        let vm = try window(on: store, saving: profile)
        await vm.connect(profile: profile)
        let table = try #require(vm.objects.first { $0.name == "audit_log" })
        let trigger = try #require(vm.objects.first { $0.name == "log_insert" })
        let before = vm.objectRoutinesKey(of: table)
        try await untilRead(vm, profile)
        #expect(vm.objectRoutinesKey(of: table) != before)

        let use = try #require(await vm.routinesUsing(table)?.value)
        #expect(use.writes.map(\.id.name) == ["log_insert"] && use.searched == 1)
        let listed = try #require(await vm.listedRoutines(using: table)?.value)
        #expect(listed == TableRoutines(use, on: table.ref) && listed.rows.map(\.way) == [.writes])
        let recorded = try #require(await vm.recordedRoutine(trigger)?.value), id = try #require(use.writes.first?.id)
        #expect(recorded.callers == [id: []] && recorded.searched == 1)
        #expect(recorded.versions[id]?.text?.contains("CREATE TRIGGER log_insert") == true)
        vm.disconnect()
        let closed = await vm.routinesUsing(table)
        #expect(closed == nil)
    }

    /// Only what a person had read once, and that has no versions.
    @Test func thePagesOfAProductionDatabaseShowWhatWasReadOnce() async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile(envColor: "production")
        defer { store.remove() }
        let vm = try window(on: store, saving: profile)
        await vm.connect(profile: profile)
        let table = try #require(vm.objects.first { $0.name == "audit_log" })
        let trigger = try #require(vm.objects.first { $0.name == "log_insert" })
        guard case .notRead(let status)? = await vm.routinesUsing(table) else {
            Issue.record("nothing says why")
            return
        }
        #expect(status.situation == .production)

        let before = vm.objectRoutinesKey(of: table)
        vm.productionRoutines.start(details: false)
        await vm.productionRoutines.check.task?.value
        #expect(vm.objectRoutinesKey(of: table) != before)
        let use = try #require(await vm.routinesUsing(table)?.value)
        #expect(use.writes.map(\.id.name) == ["log_insert"])
        let recorded = try #require(await vm.recordedRoutine(trigger)?.value)
        #expect(recorded.searched == 1 && recorded.versions.isEmpty)
        vm.disconnect()
    }

    // MARK: The review of a schema change

    /// What the review of a table without `column` finds.
    private func routines(without column: String, of name: String, in vm: WorkspaceViewModel) async throws -> RoutineReach? {
        try await routines(changing: name, in: vm) { design in design.columns.removeAll { $0.name == column } }
    }

    /// What it finds when `column` gets another name.
    private func routines(renaming column: String, of name: String, in vm: WorkspaceViewModel) async throws -> RoutineReach? {
        try await routines(changing: name, in: vm) { design in
            for place in design.columns.indices where design.columns[place].name == column { design.columns[place].name = "renamed" }
        }
    }

    private func routines(
        changing name: String, in vm: WorkspaceViewModel, _ change: (inout TableDesign) -> Void
    ) async throws -> RoutineReach? {
        let table = try #require(vm.objects.first { $0.name == name })
        let original = try #require(await vm.tableDesign(of: table))
        var edited = original
        change(&edited)
        let details = try #require(vm.reviewAlteration(original: original, edited: edited) {}?.details)
        await details.load()
        return details.reach?.routines
    }

    @Test func theReviewFindsTheTriggersThatAreStored() async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile()
        defer { store.remove() }
        let vm = try window(on: store, saving: profile)
        await vm.connect(profile: profile)
        try await untilRead(vm, profile)
        let id = RoutineID(kind: .trigger, name: "log_insert", table: TableRef(name: "orders"))
        // The catalog of the file names this one among the warnings.
        let written = try #require(try await routines(without: "order_id", of: "audit_log", in: vm))
        #expect(written.namedAbove == [id] && written.matches.isEmpty && written.searched == 1)
        let own = try #require(try await routines(without: "total", of: "orders", in: vm))
        #expect(own.namedAbove.isEmpty && own.matches.isEmpty && own.withoutColumn == 1)
        #expect(own.readAt != nil && own.uncheckedTables.isEmpty)
        // Its text reads `NEW.id`, and no warning names a renamed column.
        let renamed = try #require(try await routines(renaming: "id", of: "orders", in: vm))
        #expect(renamed.matches == [.init(id: id, basis: .text, isReadInFull: true)] && renamed.namedAbove.isEmpty)
        #expect(WatchedSQLite.opened(for: profile.name).count == 1)
        vm.disconnect()
    }

    /// As a table of a schema that is not read.
    @Test func theReviewKeepsWhatItKnowsBesideATableThatIsNotListed() async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile()
        defer { store.remove() }
        let vm = try window(on: store, saving: profile)
        await vm.connect(profile: profile)
        try await untilRead(vm, profile)
        let session = try #require(vm.session), elsewhere = TableRef(database: "archive", name: "bills")
        func reach(of tables: [TableRef]) async -> RoutineReach? {
            let details = vm.schemaReviewDetails(
                of: tables.map { PlannedStatement(sql: "x", changes: [.renameTable($0, to: "renamed")]) }, on: session
            )
            await details.load()
            return details.reach?.routines
        }
        let known = try #require(await reach(of: [elsewhere, TableRef(name: "orders")]))
        #expect(known.matches.map(\.id.name) == ["log_insert"] && known.uncheckedTables == [elsewhere])
        #expect(await reach(of: [elsewhere]) == nil)
        vm.disconnect()
    }

    @Test func theReviewOfAProductionDatabaseUsesWhatWasReadOnce() async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile(envColor: "production")
        defer { store.remove() }
        let vm = try window(on: store, saving: profile)
        await vm.connect(profile: profile)
        #expect(try await routines(without: "total", of: "orders", in: vm) == nil)
        vm.productionRoutines.start(details: false)
        await vm.productionRoutines.check.task?.value
        #expect(try await routines(without: "total", of: "orders", in: vm)?.withoutColumn == 1)
        // The text is in memory alone, and the name is found in it.
        let renamed = try #require(try await routines(renaming: "id", of: "orders", in: vm))
        #expect(renamed.matches.map(\.id.name) == ["log_insert"] && renamed.matches.map(\.basis) == [.text])
        vm.disconnect()
    }

    // MARK: Graph Explorer

    /// A trigger that writes to a table is no table that depends on it.
    @Test func blastRadiusKeepsItsNumbers() async throws {
        let store = TemporaryStoreFile(), profile = try await makeProfile()
        defer { store.remove() }
        let vm = try window(on: store, saving: profile)
        await vm.connect(profile: profile)
        try await untilRead(vm, profile)
        let node = try #require(await vm.graphObjects().first { $0.name == "audit_log" })
        #expect(await vm.graphObjects().map(\.name) == ["audit_log", "orders"])
        let overview = try #require(await vm.graphOverview(of: node.id))
        #expect(overview.dependsOn.isEmpty && overview.dependents.isEmpty && overview.blastRadius.isEmpty)
        let shown = try #require(await vm.graphRoutines(ofNode: node.id))
        let use = try #require(shown.stored.value)
        #expect(use.writes.map(\.id.name) == ["log_insert"])
        #expect(shown.listed.value?.rows.map(\.isReadInFull) == [true])

        let source = try #require(vm.graphRoutinesSource), id = try #require(use.writes.first?.id)
        source.onAction(.showRoutine(id), shown.object)
        guard case .object(let page)? = vm.activeTab else {
            Issue.record("no page of the trigger")
            return
        }
        #expect(page.object.name == "log_insert" && page.object.kind == .trigger)
        vm.disconnect()
        #expect(vm.graphRoutinesSource == nil)
    }

    // MARK: Screens

    @Test func aScreenIsToldWhereToOpen() throws {
        let store = TemporaryStoreFile()
        defer { store.remove() }
        let vm = try window(on: store), table = TableRef(database: "dbo", name: "orders")
        vm.showRoutines(at: table)
        #expect(vm.routinesTable == table)
        vm.showRoutines(at: nil)
        #expect(vm.routinesTable == nil)

        let routine = RoutineID(kind: .trigger, name: "log_insert", table: table)
        vm.timelineObject = SchemaObjectKey(database: nil, name: "orders", kind: "table")
        vm.showHistory(of: routine)
        #expect(vm.routineOfHistory == routine && vm.timelineObject == nil)
        #expect(vm.activeTab?.id == "tool:timeline")
        // As for a table: the tab keeps it until another one is asked for.
        vm.openTool(.timeline)
        #expect(vm.routineOfHistory == routine)
        vm.openSchemaHistory(at: 1)
        #expect(vm.routineOfHistory == nil)
        vm.showHistory(of: routine)
        vm.openSchemaHistory(of: SchemaObject(kind: .table, name: "orders", database: "dbo"))
        #expect(vm.routineOfHistory == nil && vm.timelineObject?.name == "orders")
        vm.showHistory(of: routine)
        vm.closeTab(id: "tool:timeline")
        vm.openTool(.timeline)
        #expect(vm.routineOfHistory == nil)
    }
}

extension WorkspaceViewModel {
    /// Waits for the readings of routines that this window has asked for, and
    /// for what follows from them in it. One that begins meanwhile can be the
    /// one that reads, and those before it then find nothing left to do.
    func untilRoutinesAreRead() async {
        while let reading = routineReadings.values.first { _ = await reading.value }
    }
}
