import AppKit
import BerryCredentials
import BerryDataSourceKit
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import BerryGraph
import BerryLicense
import BerryStore
import Foundation
import SwiftUI
import Synchronization
import Testing

@testable import BerryCore
@testable import BerryUI

/// The list that the sidebar opens, without a window.
@MainActor
@Suite("Database list")
struct DatabaseListTests {
    private struct Refusal: LocalizedError {
        var errorDescription: String? { "permission denied" }
    }

    private func listModel(_ databases: [DatabaseInfo], current: String? = "shop") async -> DatabaseListModel {
        let model = DatabaseListModel(current: current) { databases }
        await model.load()
        return model
    }

    private func row(_ name: String, _ kind: DatabaseListModel.Row.Kind) -> DatabaseListModel.Row {
        DatabaseListModel.Row(name: name, kind: kind)
    }

    private static let databases = [
        DatabaseInfo(name: "Archive"), DatabaseInfo(name: "postgres"), DatabaseInfo(name: "shop"),
        DatabaseInfo(name: "template1", isSystem: true),
    ]

    @Test("The current database is marked and system databases wait for the switch")
    func rowsAndSwitch() async {
        let model = await listModel(Self.databases)
        #expect(model.rows == [
            row("Archive", .listed), row("postgres", .listed), row("shop", .current),
        ])
        #expect(model.hasSystem)
        model.showsSystem = true
        #expect(model.rows.last == row("template1", .system))

        let onSystem = await listModel(Self.databases, current: "template1")
        #expect(onSystem.rows.last == row("template1", .current))
        let unlisted = await listModel(Self.databases, current: "hidden")
        #expect(unlisted.rows.first == row("hidden", .current))
        let none = await listModel(Self.databases, current: nil)
        #expect(none.rows.allSatisfy { $0.kind != .current })
    }

    /// SQL Server compares names without case, PostgreSQL with it.
    @Test("Another spelling of the current database is marked where no second name matches")
    func currentInAnotherSpelling() async {
        let one = await listModel([DatabaseInfo(name: "Shop")], current: "shop")
        #expect(one.rows == [row("Shop", .current)])
        let two = await listModel([DatabaseInfo(name: "Shop"), DatabaseInfo(name: "shop")], current: "shop")
        #expect(two.rows == [row("Shop", .listed), row("shop", .current)])
    }

    @Test("A search ignores case, and Return takes what was found before the name as it was typed")
    func search() async {
        let model = await listModel(Self.databases)
        model.search = " ARCH "
        #expect(model.rows == [row("Archive", .listed), row("ARCH", .typed)])
        #expect(model.submit() == "Archive" && model.asked == nil)
        model.search = "Archive"
        #expect(model.rows == [row("Archive", .listed)])
        // One of the server's own is listed, also while the switch hides it.
        model.search = "template1"
        #expect(model.rows == [row("template1", .system)] && model.submit() == "template1")
    }

    @Test("Return on part of the current name goes to the current database")
    func partOfTheCurrentName() async {
        let model = await listModel(Self.databases)
        for text in ["sho", "shop"] {
            model.search = text
            #expect(model.chosen == row("shop", .current) && model.submit() == "shop", "\(text)")
        }
    }

    @Test("A typed name that the server does not list is asked about before it opens", arguments: [false, true])
    func anUnlistedName(makesDatabases: Bool) async throws {
        let model = DatabaseListModel(current: "shop", makesDatabases: makesDatabases) { Self.databases }
        await model.load()
        model.search = "elsewhere"
        #expect(model.submit() == nil && model.asked == "elsewhere")
        #expect(try #require(model.question).contains("first document") == makesDatabases)
        #expect(model.submit() == "elsewhere")

        // With a click as with Return, and another text takes the question away.
        model.withdraw()
        #expect(model.choose(row("elsewhere", .typed)) == nil && model.asked == "elsewhere")
        model.search = "elsewher"
        #expect(model.asked == nil && model.question == nil)
    }

    @Test("Return opens nothing while the list is read")
    func returnWhileLoading() async {
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let model = DatabaseListModel(current: "shop") {
            start.finish()
            for await _ in gate {}
            return Self.databases
        }
        let load = Task { await model.load() }
        for await _ in started {}
        for text in ["sho", "arch"] {
            model.search = text
            #expect(model.isLoading && model.submit() == nil && model.asked == nil, "\(text)")
        }
        open.finish()
        await load.value
        #expect(model.submit() == "Archive")
    }

    @Test("The arrow keys move through the list and stop at its ends")
    func arrows() async {
        let model = await listModel(Self.databases)
        #expect(model.chosen == nil)
        model.select(1)
        #expect(model.selection?.name == "Archive")
        model.select(-1)
        #expect(model.selection?.name == "Archive")
        for _ in 0..<5 { model.select(1) }
        #expect(model.selection?.name == "shop")
        model.search = "post"
        #expect(model.selection == nil && model.chosen?.name == "postgres")
    }

    @Test("Without a list the reason is shown and a typed name can be opened")
    func refusedList() async {
        let model = DatabaseListModel(current: "shop") { throw Refusal() }
        await model.load()
        #expect(model.refusal == "permission denied" && !model.isLoading)
        #expect(model.rows == [row("shop", .current)])
        model.search = "archive"
        #expect(model.chosen == row("archive", .typed))
        #expect(model.submit() == nil && model.question?.contains("could not be listed") == true)
    }
}

/// Windows for the databases of one server, which answers from memory.
@MainActor
@Suite("Database windows")
struct DatabaseWindowTests {
    @MainActor
    private struct Fixture {
        let server: StubDatabaseServer
        let profile: ConnectionProfile
        let store: BerryStore
        /// The window of the connection's own database `shop`.
        let own: WorkspaceViewModel
        let path: String

        var archive: DatabaseWorkspaceTarget { DatabaseWorkspaceTarget(profileID: profile.id, database: "archive") }

        func window(on database: String) async throws -> WorkspaceViewModel {
            let window = try server.window(on: path)
            await window.connectDatabaseWorkspace(DatabaseWorkspaceTarget(profileID: profile.id, database: database))
            #expect(window.errorMessage == nil)
            return window
        }
    }

    /// Answers in place of a person and keeps what the question named.
    @MainActor
    private final class Asked {
        var items: [UnsavedWork.Item] = []

        func discard(_ work: UnsavedWork, _ window: NSWindow?, _ reply: @escaping @MainActor (UnsavedWork.Answer) -> Void) {
            items = work.items
            reply(.discard)
        }
    }

    private func with(
        _ change: (inout ConnectionProfile) -> Void = { _ in }, _ body: (Fixture) async throws -> Void
    ) async throws {
        let file = TemporaryStoreFile(), server = StubDatabaseServer()
        var profile = server.profile
        change(&profile)
        let profileID = profile.id
        defer {
            for workspace in WorkspaceViewModel.openWorkspaces.allObjects where workspace.activeProfileID == profileID {
                workspace.disconnect()
            }
            file.remove()
        }
        let store = try BerryStore(path: file.path)
        try store.save(profile)
        let own = try server.window(on: file.path)
        await own.connect(profile: profile)
        let fixture = Fixture(server: server, profile: profile, store: store, own: own, path: file.path)
        try await body(fixture)
    }

    private func document(_ text: String, in window: WorkspaceViewModel) throws -> EditorDocument {
        window.newEditorTab(title: text)
        guard case .editor(let document) = window.activeTab else { throw DriverError.unsupported("no editor opened") }
        // Typed, since a tab with the text it was opened with has nothing to lose.
        document.text = text
        #expect(window.persistEditor(document))
        return document
    }

    @Test("After a USE the list marks the database the connection is in")
    func currentAfterUse() async throws {
        try await with { fixture in
            #expect(fixture.own.shownDatabaseName == "shop" && fixture.own.hasDatabaseList)
            let connection = try #require(fixture.own.session?.connection as? SwitchingConnection)
            await connection.use("archive")
            try await fixture.own.refreshObjects()
            #expect(fixture.own.shownDatabaseName == "archive")
            #expect(try await fixture.own.databasesOfServer().map(\.name) == ["archive", "maintenance", "shop"])
        }
    }

    @Test("After a USE the names of the database that the connection opened are still to be had")
    func namesAfterUse() async throws {
        try await with { fixture in
            let window = fixture.own
            let object = SchemaObjectKey(database: "public", name: "orders", kind: "table")
            func edit(_ value: String, over former: String? = nil) -> SchemaAnnotations.Edit {
                SchemaAnnotations.Edit(place: SchemaAnnotation.Place(object: object), field: .displayName, value: value, former: former)
            }
            func values(in database: String? = nil) async throws -> [String] {
                try #require(try await window.annotations(in: database)).all().map(\.value)
            }
            let first = edit("Sales")
            _ = try await window.changeAnnotations { try $0.confirm([first], by: nil, seen: [:], at: Date()) }
            #expect(try await values() == ["Sales"])

            let connection = try #require(window.session?.connection as? SwitchingConnection)
            await connection.use("archive")
            try await window.refreshObjects()
            #expect(window.session?.openedIn.name == "shop" && window.shownDatabaseName == "archive")
            #expect(try await values().isEmpty)
            #expect(try await values(in: "shop") == ["Sales"])

            let here = edit("Old sales"), there = edit("Purchases", over: "Sales")
            _ = try await window.changeAnnotations { try $0.confirm([here], by: nil, seen: [:], at: Date()) }
            _ = try await window.changeAnnotations(in: "shop") { try $0.confirm([there], by: nil, seen: [:], at: Date()) }
            #expect(try await values() == ["Old sales"])
            #expect(try await values(in: "archive") == ["Old sales"])
            #expect(try await values(in: "shop") == ["Purchases"])
        }
    }

    @Test("After a USE the lists show the names of the database that the connection is in")
    func listedNamesAfterUse() async throws {
        try await with { fixture in
            let window = fixture.own
            @MainActor func shown() async throws -> [String] {
                await window.givenNamesReading?.value
                return window.objects.compactMap { window.nameSearch.givenName(of: $0) }
            }
            let listed = try #require(window.objects.first { $0.kind.isRelational })
            let place = SchemaAnnotation.Place(object: SchemaObjectKey(listed))
            let edit = SchemaAnnotations.Edit(place: place, field: .displayName, value: "Sales", former: nil)
            _ = try await window.changeAnnotations { try $0.confirm([edit], by: nil, seen: [:], at: Date()) }
            #expect(try await shown() == ["Sales"])

            let connection = try #require(window.session?.connection as? SwitchingConnection)
            for (database, names) in [("archive", []), ("shop", ["Sales"])] as [(String, [String])] {
                await connection.use(database)
                try await window.refreshObjects()
                #expect(try await shown() == names)
            }
        }
    }

    /// The stub with transactions, which a connection beside the session needs.
    private struct SideReadingDriver: DatabaseDriver {
        static let id = DriverID.sqlserver
        static let displayName = "Stub"
        static let capabilities = Capabilities(transactions: true, multipleDatabases: true)
        static let dialect: any SQLDialect = StubDatabaseDriver.dialect

        func connect(_ config: ConnectionConfig) async throws -> any DriverConnection { try await StubDatabaseDriver().connect(config) }
    }

    private final class Count: Sendable {
        private let value = Mutex(0)
        var current: Int { value.withLock { $0 } }
        func add() { value.withLock { $0 += 1 } }
    }

    @Test("A server in production is not asked how it compares names, only to show them", arguments: [true, false])
    func collationInProduction(isProduction: Bool) async throws {
        try await with({
            $0.driverID = "sqlserver"
            if isProduction { $0.environment = .production }
        }) { fixture in
            let window = fixture.own, opened = Count()
            window.disconnect()
            window.connectionManager = ConnectionManager(driverType: { _ in SideReadingDriver.self })
            window.objectConnections = ObjectConnections(reads: MetadataConnections(driverType: { _ in
                opened.add()
                return SideReadingDriver.self
            }))
            await window.connect(profile: fixture.profile)
            await window.givenNamesReading?.value
            #expect(window.session?.isProduction == isProduction && opened.current == 0)

            // In another case, so the collation decides.
            let listed = try #require(window.objects.first)
            let table = SchemaObjectKey(database: listed.database, name: listed.name.uppercased(), kind: "table")
            let edit = SchemaAnnotations.Edit(place: SchemaAnnotation.Place(object: table), field: .displayName, value: "Sales", former: nil)
            let names = SchemaAnnotations(store: fixture.store, profileID: fixture.profile.id, catalog: "shop", engine: .sqlserver)
            #expect(try names.confirm([edit], by: nil, seen: [:], at: Date()).isEmpty)
            window.readGivenNames(again: true)
            await window.givenNamesReading?.value
            #expect((opened.current > 0) == !isProduction)
        }
    }

    @Test("The assistant's panel says when a USE took its conversation to another database")
    func assistantNoteAfterUse() async throws {
        try await with { fixture in
            let other = try await fixture.window(on: "archive")
            #expect(fixture.own.assistantNote == nil)
            #expect(other.assistantNote?.contains("works with “archive”") == true)

            for (window, elsewhere, back) in [(fixture.own, "archive", "shop"), (other, "shop", "archive")] {
                let note = window.assistantNote
                let connection = try #require(window.session?.connection as? SwitchingConnection)
                await connection.use(elsewhere)
                try await window.refreshObjects()
                #expect(window.assistantNote?.contains("is in “\(elsewhere)” now") == true)
                await connection.use(back)
                try await window.refreshObjects()
                #expect(window.assistantNote == note)
            }
        }
    }

    @Test("Engines without databases show nothing")
    func enginesWithoutDatabases() async throws {
        for driver in DriverID.allCases {
            let profile = ConnectionProfile(driverID: driver.rawValue, name: "any")
            #expect(profile.hasDatabases == [.postgres, .mysql, .sqlserver, .mongodb].contains(driver), "\(driver)")
        }
        DriverRegistry.register(SQLiteDriver.self)
        let database = TemporaryStoreFile()
        defer { database.remove() }
        // An empty file is a database without tables; the driver makes none.
        #expect(FileManager.default.createFile(atPath: database.path, contents: nil))
        let window = try WorkspaceViewModel(storePath: ":memory:")
        window.intelligenceEntitled = false
        await window.connect(profile: ConnectionProfile(driverID: "sqlite", name: "file", filePath: database.path))
        #expect(window.session != nil && !window.hasDatabaseList && window.shownDatabaseName == nil)
        await window.openSQLiteFile(at: URL(fileURLWithPath: database.path))
        #expect(window.activeProfileID == nil && !window.hasDatabaseList)
        window.disconnect()
    }

    @Test("Another database opens in a second window and the first stays as it is")
    func aSecondWindow() async throws {
        try await with { fixture in
            let text = try document("SELECT 1", in: fixture.own)
            let session = try #require(fixture.own.session)
            #expect(WorkspaceViewModel.workspace(on: fixture.archive) == nil)

            let other = try await fixture.window(on: "archive")

            #expect(other.otherDatabase == "archive" && other.activeProfileID == fixture.profile.id)
            #expect(other.objects.map(\.name).sorted() == ["invoices", "orders"])
            #expect(other.windowTitle == "\(fixture.server.name) — archive")
            #expect(WorkspaceViewModel.workspace(on: fixture.archive) === other)
            #expect(fixture.own.session?.id == session.id && fixture.own.otherDatabase == nil)
            #expect(fixture.own.tabs.map(\.id) == ["editor:\(text.id.uuidString)"] && other.tabs.isEmpty)
            #expect(try fixture.store.allProfiles().map(\.database) == ["shop"])
        }
    }

    @Test("The connection's own database gets an ordinary window")
    func theOwnDatabase() async throws {
        try await with { fixture in
            let again = try await fixture.window(on: "shop")
            #expect(again.windowTarget == nil && again.otherDatabase == nil && again.schemaProfileID == fixture.profile.id)
            let target = DatabaseWorkspaceTarget(profileID: fixture.profile.id, database: "shop")
            #expect(WorkspaceViewModel.workspace(on: target) != nil)
            // A list can spell the name in another way.
            let spelled = fixture.own.target(for: "SHOP", among: [DatabaseInfo(name: "SHOP")])
            #expect(spelled?.database == "shop")
        }
    }

    @Test("A window that macOS restores connects only when somebody chooses Connect")
    func aRestoredWindowWaits() async throws {
        try await with { fixture in
            let opened = fixture.server.openedDatabases
            let restored = try JSONDecoder().decode(DatabaseWorkspaceTarget.self, from: JSONEncoder().encode(fixture.archive))
            let window = try fixture.server.window(on: fixture.path)
            let size = CGSize(width: 40, height: 40)
            let view = Color.clear.modifier(DatabaseWindow(target: .constant(restored), viewModel: window, onConnect: {}))
            _ = try await ViewSnapshot.picture(of: view, size: size)

            #expect(window.disconnectedTarget == restored && window.session == nil)
            #expect(window.windowTitle == "\(fixture.server.name) — archive")
            #expect(fixture.server.openedDatabases == opened)

            // The same view connects by itself for a database that somebody
            // chose, so the one above had its chance.
            let chosen = fixture.archive
            chosen.authorizeInitialConnection()
            let byChoice = try fixture.server.window(on: fixture.path)
            let opening = Color.clear.modifier(DatabaseWindow(target: .constant(chosen), viewModel: byChoice, onConnect: {}))
            _ = try await ViewSnapshot.picture(of: opening, size: size, prepare: { _ in
                try await until { @MainActor in byChoice.otherDatabase == "archive" && !byChoice.isConnecting }
            })
            #expect(window.disconnectedTarget == restored && window.session == nil && !window.isConnecting)

            await window.connectDatabaseWorkspace(restored)
            #expect(window.otherDatabase == "archive" && window.disconnectedTarget == nil)
            window.disconnect()
            #expect(window.disconnectedTarget == restored)
        }
    }

    @Test("A database that is gone says so and the window stays for it")
    func aMissingDatabase() async throws {
        try await with { fixture in
            let window = try fixture.server.window(on: fixture.path)
            let missing = DatabaseWorkspaceTarget(profileID: fixture.profile.id, database: "missing")
            await window.connectDatabaseWorkspace(missing)
            #expect(window.errorMessage?.contains("missing") == true && window.disconnectedTarget == missing)
            // The list for this window comes from the one that is connected.
            #expect(try await window.databasesOfServer().contains(where: { $0.name == "archive" }))
        }
    }

    @Test("A database that is dropped while it is open is said in its window")
    func aDroppedDatabase() async throws {
        try await with { fixture in
            let other = try await fixture.window(on: "archive")
            let text = try document("SELECT 2", in: other)
            await fixture.server.drop("archive")
            try? await other.refreshObjects()
            try await until { await other.lostDatabase == "archive" }
            #expect(other.tabs.map(\.id) == ["editor:\(text.id.uuidString)"])
            #expect(fixture.own.lostDatabase == nil)

            other.disconnect()
            #expect(other.lostDatabase == nil)
        }
    }

    @Test("A list that cannot have the database does not say that it is gone")
    func aListWithoutTheDatabase() {
        func isListed(_ name: String, _ names: [String], readIn place: String? = nil, _ driver: DriverID?) -> Bool? {
            let databases = names.map { DatabaseInfo(name: $0, isSystem: $0 == "master") }
            return WorkspaceViewModel.isListed(name, among: databases, readIn: place, driver: driver)
        }
        // Azure SQL Database lists the one it is read in and `master`.
        #expect(isListed("archive", ["master", "shop"], readIn: "shop", .sqlserver) == nil)
        #expect(isListed("archive", ["master", "sales", "shop"], readIn: "shop", .sqlserver) == false)
        #expect(isListed("archive", ["master", "shop"], .sqlserver) == false)
        #expect(isListed("archive", ["shop"], readIn: "shop", .mysql) == false)
        #expect(isListed("archive", [], .mysql) == nil)
        // PostgreSQL alone keeps names apart that differ in case.
        #expect(isListed("Shop", ["shop"], .sqlserver) == true && isListed("Shop", ["shop"], .postgres) == false)
    }

    @Test("Another MongoDB database keeps the account of the saved connection")
    func theAuthDatabaseOfMongoDB() {
        func opened(database: String?, auth: String?) -> ConnectionProfile {
            ConnectionProfile(driverID: "mongodb", name: "m", database: database, mongoAuthDatabase: auth).opening("archive")
        }
        #expect(opened(database: "shop", auth: nil).mongoAuthDatabase == "shop")
        #expect(opened(database: "shop", auth: "users").mongoAuthDatabase == "users")
        #expect(opened(database: nil, auth: "").mongoAuthDatabase == "admin")
        #expect(opened(database: "shop", auth: nil).database == "archive")
        let own = ConnectionProfile(driverID: "mongodb", name: "m", database: "shop")
        #expect(own.opening(nil).mongoAuthDatabase == nil && own.opening(nil).database == "shop")
    }

    @Test("A protected connection is protected in every window from the start")
    func protectionFromTheStart() async throws {
        try await with({ profile in
            profile.envColor = "production"
            profile.isReadOnly = true
            profile.asksForOwner = true
        }) { fixture in
            let other = try await fixture.window(on: "archive")
            let protection = try #require(other.session?.protection)
            #expect(protection.isReadOnly && protection.asksForOwner && protection.isProduction)
            #expect(other.isProductionSession)
        }
    }

    @Test("Protection that is set in one window holds in the others at once")
    func protectionSetLater() async throws {
        try await with { fixture in
            let other = try await fixture.window(on: "archive")
            #expect(other.session?.protection.isReadOnly == false)
            var stricter = fixture.profile
            stricter.envColor = "production"
            stricter.isReadOnly = true
            stricter.asksForOwner = true
            fixture.own.save(profile: stricter, secrets: ConnectionSecrets())
            let protection = try #require(other.session?.protection)
            #expect(protection.isReadOnly && protection.asksForOwner && protection.isProduction)
            #expect(other.isProductionSession)
        }
    }

    @Test("Connecting again goes to the database of the window")
    func connectingAgain() async throws {
        try await with { fixture in
            let other = try await fixture.window(on: "archive")
            let first = try #require(other.session?.id)
            other.reconnect()
            try await until { await MainActor.run { !other.isConnecting && other.session != nil && other.session?.id != first } }
            #expect(other.otherDatabase == "archive")

            await other.connectAgain(fixture.profile)
            #expect(other.otherDatabase == "archive")
            // Chosen in the list of connections, it is the saved database.
            await other.connect(profile: fixture.profile)
            #expect(other.otherDatabase == nil && other.windowTarget == nil && other.shownDatabaseName == "shop")
        }
    }

    @Test("Each database keeps its own editor texts")
    func editorTexts() async throws {
        try await with { fixture in
            let ownText = try document("SELECT 'own'", in: fixture.own)
            let other = try await fixture.window(on: "archive")
            let otherText = try document("SELECT 'other'", in: other)
            let kept = try fixture.store.editorSessions(profileID: fixture.profile.id)
            #expect(Set(kept.map(\.databaseName)) == [nil, "archive"])

            fixture.own.disconnect()
            other.disconnect()
            await other.connectAgain(fixture.profile)
            #expect(other.tabs.map(\.id) == ["editor:\(otherText.id.uuidString)"])
            await fixture.own.connect(profile: fixture.profile)
            #expect(fixture.own.tabs.map(\.id) == ["editor:\(ownText.id.uuidString)"])
        }
    }

    @Test("A text that is open in one window is not opened in a second one on the same database")
    func oneWindowForEachText() async throws {
        try await with { fixture in
            let first = try await fixture.window(on: "archive")
            let text = try document("SELECT 'typed'", in: first)
            let second = try await fixture.window(on: "archive")
            #expect(second.tabs.isEmpty)

            // Of a closed window only the tab in a window of its own goes on.
            let other = try document("SELECT 'left behind'", in: first)
            first.detachTab("editor:\(text.id.uuidString)")
            first.closeWorkspace()
            let third = try await fixture.window(on: "archive")
            #expect(third.tabs.map(\.id) == ["editor:\(other.id.uuidString)"])
            first.disconnect()
        }
    }

    @Test("A window that waits goes to the one that has the database open, before it connects a second time")
    func goesToTheOpenWindow() async throws {
        try await with { fixture in
            let waiting = try fixture.server.window(on: fixture.path), sameWait = try fixture.server.window(on: fixture.path)
            waiting.windowTarget = fixture.archive
            sameWait.windowTarget = fixture.archive
            let frame = NSRect(x: 0, y: 0, width: 40, height: 40)
            let windows = [waiting, sameWait].map { _ in NSWindow(contentRect: frame, styleMask: [], backing: .buffered, defer: true) }
            (waiting.window, sameWait.window) = (windows[0], windows[1])
            defer { for window in windows { window.orderOut(nil) } }
            // One that waits as well does not keep this one from connecting.
            #expect(!WorkspaceViewModel.focus(on: fixture.archive, insteadOf: waiting))

            await sameWait.connectDatabaseWorkspace(fixture.archive)
            #expect(WorkspaceViewModel.workspace(on: fixture.archive) === sameWait)
            #expect(WorkspaceViewModel.focus(on: fixture.archive, insteadOf: waiting))
            #expect(waiting.disconnectedTarget?.database == "archive" && waiting.session == nil)
        }
    }

    @Test("Saved queries belong to the connection")
    func savedQueries() async throws {
        try await with { fixture in
            let other = try await fixture.window(on: "archive")
            other.saveSavedQuery(name: "Totals", sql: "SELECT 1", folder: nil, global: false)
            #expect(fixture.own.loadSavedQueries().map(\.name) == ["Totals"])
            #expect(fixture.own.loadSavedQueries().first?.profileID == fixture.profile.id)
        }
    }

    @Test("One history, which starts with the database of the window")
    func history() async throws {
        try await checkHistory(on: "postgres", inOtherWindow: ["SELECT 'archive'"])
        // A USE can have moved the connection there, so the entry is not left out.
        for driverID in ["mysql", "sqlserver"] {
            try await checkHistory(on: driverID, inOtherWindow: ["SELECT 'unknown'", "SELECT 'archive'"])
        }
    }

    private func checkHistory(on driverID: String, inOtherWindow expected: [String]) async throws {
        try await with({ $0.driverID = driverID }) { fixture in
            let other = try await fixture.window(on: "archive")
            let sink = StoreHistorySink(store: fixture.store)
            for (index, database) in ["shop", "archive", nil].enumerated() {
                sink.record(ExecutedStatement(
                    profileID: fixture.profile.id, sql: "SELECT '\(database ?? "unknown")'",
                    startedAt: Date(timeIntervalSince1970: 1_766_400_000 + Double(index)), duration: .milliseconds(1),
                    status: .success, rowCount: 1, errorMessage: nil, database: database
                ))
            }
            @MainActor func listed(in window: WorkspaceViewModel) -> [String] {
                window.refreshHistory(search: "")
                return window.historyEntries.map(\.sql)
            }
            #expect(listed(in: other) == expected, "\(driverID)")
            #expect(listed(in: fixture.own) == ["SELECT 'unknown'", "SELECT 'shop'"])
            #expect(other.slowestQueries().map(\.sql) == ["SELECT 'archive'"])
            other.showsAllHistory = true
            #expect(listed(in: other).count == 3)
            #expect(fixture.own.slowestQueries().count == 2)
        }
    }

    @Test("A connection saved without a database keeps the schema changes between its plans")
    func schemaChangesWithoutASavedName() async throws {
        try await with({ $0.driverID = "sqlserver" }) { fixture in
            // The server opened `shop` for it.
            var unnamed = fixture.profile
            unnamed.database = nil
            #expect(unnamed.ownDatabase == nil)
            @MainActor func isShown(_ database: String?) -> Bool {
                let raw = RawPlan(format: .postgresJSON, columns: [], rows: [])
                return PlanLibrary.isOfStoredSchema(KeptPlan(raw, engine: .sqlserver, statement: nil, database: database), of: unnamed)
            }
            let other = try await fixture.window(on: "archive")
            #expect(isShown("shop") && isShown("Shop"))
            #expect(!isShown("archive") && !isShown(nil))
            // Another window does not tell what the connection opens itself.
            fixture.own.disconnect()
            #expect(other.session != nil && !isShown("archive"))
        }
    }

    @Test("Clear All deletes the statements of the database that is listed, and says which")
    func clearingTheHistory() async throws {
        try await with({ $0.driverID = "mysql" }) { fixture in
            let other = try await fixture.window(on: "archive")
            let elsewhere = ConnectionProfile(driverID: "mysql", name: "elsewhere")
            try fixture.store.save(elsewhere)
            let entries = [
                ("archive", fixture.profile.id), ("shop", fixture.profile.id), (nil, fixture.profile.id), ("archive", elsewhere.id),
            ] as [(String?, UUID)]
            for (index, (database, profileID)) in entries.enumerated() {
                try fixture.store.record(QueryHistoryEntry(
                    profileID: profileID, sql: "\(index)", startedAt: Date(timeIntervalSince1970: 1_766_400_000 - Double(index)),
                    durationMS: 1, status: "success", databaseName: database
                ))
            }
            // `QueryService.historySink` is process-wide, so a statement of a
            // test that runs beside this one can end up in this store.
            func kept() throws -> [String] {
                try fixture.store.history(for: .all)
                    .filter { $0.profileID == fixture.profile.id || $0.profileID == elsewhere.id }.map(\.sql)
            }

            #expect(other.historyClearing.question.contains("“archive”"))
            #expect(other.historyClearing.detail(isSearching: false).contains("not recorded are kept"))
            other.refreshHistory(search: "")
            #expect(!other.clearsNoHistory)
            other.clearHistory()
            #expect(try kept() == ["1", "2", "3"])
            // What is still listed stays on screen, and only All Databases
            // deletes it.
            #expect(other.historyEntries.map(\.sql) == ["2"] && other.clearsNoHistory)
            other.showsAllHistory = true
            other.refreshHistory(search: "")
            #expect(!other.clearsNoHistory)
            other.showsAllHistory = false

            #expect(fixture.own.historyClearing.detail(isSearching: true).contains("not recorded are deleted"))
            fixture.own.clearHistory()
            #expect(try kept() == ["3"])

            other.showsAllHistory = true
            #expect(other.historyClearing == HistoryClearing(scope: .profile(fixture.profile.id)))
            other.disconnect()
            #expect(other.historyClearing == HistoryClearing())
        }
    }

    @Test("The history of a MongoDB connection has what ran in the database of the window")
    func historyOfMongoDB() async throws {
        try await with({ $0.driverID = "mongodb" }) { fixture in
            let other = try await fixture.window(on: "archive")
            // The entries of an earlier version do not name their database.
            try fixture.store.record(QueryHistoryEntry(
                profileID: fixture.profile.id, sql: "db.old.find()", startedAt: Date(timeIntervalSince1970: 1_766_400_000),
                durationMS: 1, status: "success"
            ))
            for window in [fixture.own, other] {
                let session = try #require(window.dataSourceSession)
                let text = "db.orders.find({ window: \"\(session.workingDatabase ?? "unknown")\" })"
                // Every view model of another suite replaces the sink, so a
                // run that left no entry is repeated.
                for _ in 0..<50 {
                    QueryService.historySink = StoreHistorySink(store: fixture.store)
                    let shell = MongoShellTabState(title: "Shell", text: text)
                    shell.run(session: session, applyWrites: { _ in DataSourceBatchOutcome(succeeded: 0, outcome: .succeeded) })
                    await shell.waitUntilFinished()
                    if try fixture.store.history(for: .all).contains(where: { $0.sql == text }) { break }
                }
            }
            let ofShop = "db.orders.find({ window: \"shop\" })", ofArchive = "db.orders.find({ window: \"archive\" })"
            @MainActor func listed(in window: WorkspaceViewModel) -> [String] {
                window.refreshHistory(search: "")
                return window.historyEntries.map(\.sql)
            }
            #expect(listed(in: fixture.own) == [ofShop, "db.old.find()"])
            #expect(listed(in: other) == [ofArchive])
            #expect(fixture.own.slowestQueries().count == 2)
            #expect(other.slowestQueries().map(\.sql) == [ofArchive])
        }
    }

    @Test("What was done in the window of another database names it in the log that the assistant reads")
    func loggedActions() async throws {
        try await with { fixture in
            let other = try await fixture.window(on: "archive")
            fixture.own.logWorkspaceAction("tab_opened", description: "Opened tab \"orders\"")
            #expect(try fixture.store.recentWorkspaceActions(profileID: fixture.profile.id).map(\.description) == ["Opened tab \"orders\""])
            other.logWorkspaceAction("tab_opened", description: "Opened tab \"orders\"")
            let logged = try fixture.store.recentWorkspaceActions(profileID: fixture.profile.id).map(\.description)
            #expect(logged.contains("Opened tab \"orders\" in the database \"archive\"") && logged.count == 2)
        }
    }

    @Test("The stored schema is neither read nor written for another database")
    func theStoredSchema() async throws {
        try await with { fixture in
            // As a pass in the connection's own database left it.
            _ = try fixture.store.applySchemaListing(
                profileID: fixture.profile.id,
                objects: [SchemaListedObject(database: "shop", name: "orders", kind: "table", fingerprint: nil)],
                relations: nil, now: Date(timeIntervalSince1970: 1_766_400_000)
            )
            let stored = try #require(try fixture.store.schemaGraphState(profileID: fixture.profile.id))
            let other = try await fixture.window(on: "archive")
            other.intelligenceEntitled = true
            #expect(other.schemaProfileID == nil && other.schemaStatus.situation == .otherDatabase)
            #expect(other.graphExecutor(profileID: fixture.profile.id) == nil)
            #expect(fixture.own.graphExecutor(profileID: fixture.profile.id) != nil)
            await other.harvestGraphNow()
            #expect(try await other.timelineSnapshots().isEmpty)
            #expect(try fixture.store.schemaGraphState(profileID: fixture.profile.id)?.revision == stored.revision)
            #expect(other.feedbackID(of: "unused-index") == "archive/unused-index")
            #expect(fixture.own.feedbackID(of: "unused-index") == "unused-index")
        }
    }

    @Test("A finding dismissed in the window of another database is hidden there alone, also under its former id")
    func aDismissedFinding() async throws {
        try await with { fixture in
            let other = try await fixture.window(on: "archive")
            func finding(_ table: String) -> Insight {
                Insight(
                    id: "schema.missing_pk.public.\(table)", formerID: "schema.missing_pk.\(table)", severity: .warning,
                    category: .schema, title: table, detail: ""
                )
            }
            let findings = [finding("logs"), finding("events"), finding("jobs")]
            other.recordInsightDismissed("schema.missing_pk.logs")
            other.recordInsightDismissed("schema.missing_pk.public.events")
            let dismissed = try fixture.store.dismissedInsightIDs(profileID: fixture.profile.id)
            #expect(dismissed == ["archive/schema.missing_pk.logs", "archive/schema.missing_pk.public.events"])
            #expect(other.withoutDismissed(findings, dismissed) == [finding("jobs")])
            #expect(fixture.own.withoutDismissed(findings, dismissed) == findings)
        }
    }

    @Test("A dismissed finding does not hide the one about a table with a dot in its name")
    func aFormerIDThatAnotherFindingHas() throws {
        func finding(_ schema: String, _ table: String) -> Insight {
            Insight(
                id: "schema.missing_pk.\(schema).\(table)", formerID: "schema.missing_pk.\(table)", severity: .warning,
                category: .schema, title: table, detail: ""
            )
        }
        let window = try WorkspaceViewModel(storePath: ":memory:")
        let dotted = finding("crm", "shop.logs")
        #expect(window.withoutDismissed([finding("shop", "logs"), dotted], ["schema.missing_pk.shop.logs"]) == [dotted])
        #expect(window.withoutDismissed([dotted], ["schema.missing_pk.shop.logs"]).isEmpty)
    }

    @Test("The baseline of a connection is not shown for another database")
    func theSchemaBaseline() async throws {
        try await with { fixture in
            let driver = try #require(fixture.profile.driver)
            let engine = try #require(SchemaSnapshot.Engine(driver: driver))
            let orders = SchemaSnapshot.Object(
                key: SchemaObjectKey(database: "public", name: "orders", kind: "table"),
                definition: SchemaDefinition(columns: [], indexes: []), rules: nil
            )
            let pinned = SchemaSnapshot(
                engine: engine, version: "", readAt: Date(timeIntervalSince1970: 1_766_400_000), schemas: ["public"], objects: [orders]
            )
            _ = try SchemaBaselines(store: fixture.store).pin(pinned, from: .now, for: fixture.profile.id, at: pinned.readAt)
            let other = try await fixture.window(on: "archive")
            for window in [other, fixture.own] { window.intelligenceEntitled = true }
            await other.reloadSchemaBaseline()
            await fixture.own.reloadSchemaBaseline()
            #expect(fixture.own.pinnedSchema != nil && fixture.own.manualBaseline != .otherDatabase)
            #expect(other.pinnedSchema == nil && other.manualBaseline == .otherDatabase)
            #expect(!other.makeSchemaBaselineScreen().canPin)
        }
    }

    @Test("Deleting the connection names the texts of every window and ends them all")
    func deletion() async throws {
        try await with { fixture in
            let other = try await fixture.window(on: "archive")
            _ = try document("SELECT 'other'", in: other)
            let closed = try await fixture.window(on: "maintenance")
            _ = try document("SELECT 'closed'", in: closed)
            closed.disconnect()
            let waiting = try fixture.server.window(on: fixture.path)
            waiting.windowTarget = fixture.archive
            let asked = Asked()
            fixture.own.askAboutUnsavedWork = asked.discard

            fixture.own.confirmingDeletion(of: fixture.profile, window: nil)

            #expect(asked.items.contains(.text(of: "SELECT 'other'")) && asked.items.contains(.text(of: "SELECT 'closed'")))
            #expect(asked.items.count == 2)
            #expect(fixture.own.session == nil && other.session == nil)
            #expect(waiting.disconnectedTarget == nil && other.disconnectedTarget == nil)
            #expect(other.profiles.isEmpty)
            await other.connectDatabaseWorkspace(fixture.archive)
            #expect(other.session == nil && other.errorMessage != nil)
        }
    }

    @Test("Closing the window of another database closes its session")
    func closingTheWindow() async throws {
        try await with { fixture in
            let other = try await fixture.window(on: "archive")
            let manager = other.connectionManager
            #expect(await manager.openSessionCount == 1)
            other.closeWorkspace()
            try await until { await manager.openSessionCount == 0 }
            #expect(WorkspaceViewModel.workspace(on: fixture.archive) == nil)
        }
    }

    @Test("A write question and the assistant's card name the database, on SQL and on MongoDB", arguments: ["postgres", "mongodb"])
    func writeQuestions(driverID: String) async throws {
        try await with({ $0.driverID = driverID }) { fixture in
            let drop: [DataSourceChangeSet] = [.dropCollection(collection: "orders")]
            let offline = try #require(URL(string: "https://example.invalid"))
            let controller = AIPanelController(
                license: LicenseManager(client: LicenseClient(baseURL: offline)), backendURL: offline, store: fixture.store
            )
            controller.useOfflineAccount()
            let other = try await fixture.window(on: "archive")
            for (window, database) in [(fixture.own, "shop"), (other, "archive")] {
                let asked = GateTestPrompter(.decline)
                if let session = window.session {
                    _ = await QueryService.authorize(["DROP TABLE orders"], on: session, presenter: asked)
                } else if let session = window.dataSourceSession {
                    _ = await DataSourceWriteGate.authorize(drop, on: session, presenter: asked)
                }
                let named: [String?] = asked.prompts.map { $0.target.databaseName }
                #expect(named == [database])
                controller.bind(
                    session: window.session, dataSourceSession: window.dataSourceSession, catalog: nil, objects: [],
                    profileID: fixture.profile.id, database: window.databaseWorkspaceTarget?.database
                )
                #expect(controller.approvalPlace?.contains("“\(database)”") == true)
            }
        }
    }

    @Test("A question about a MongoDB account names the database that keeps it", arguments: [nil, "admin"] as [String?])
    func accountQuestions(authDatabase: String?) async throws {
        try await with({ profile in
            profile.driverID = "mongodb"
            profile.envColor = "production"
            profile.mongoAuthDatabase = authDatabase
        }) { fixture in
            let keeper: String? = authDatabase ?? "shop"
            let other = try await fixture.window(on: "archive")
            for window in [fixture.own, other] {
                let session = try #require(window.dataSourceSession)
                let asked = GateTestPrompter(.decline)
                _ = await DataSourceWriteGate.applyCreateUser(
                    username: "ann", password: "pw", roles: ["read"], on: session, presenter: asked
                )
                _ = await DataSourceWriteGate.applyPasswordChange(of: "ann", to: "pw", on: session, presenter: asked)
                _ = await DataSourceWriteGate.applyDropUser(username: "ann", on: session, presenter: asked)
                let named: [String?] = asked.prompts.map { $0.target.databaseName }
                #expect(named == [keeper, keeper, keeper], "\(session.workingDatabase ?? "none")")
            }
        }
    }

    @Test("The windows of a MongoDB connection all go on with the new password of its account")
    func aNewPasswordInEveryWindow() async throws {
        try await with({ $0.driverID = "mongodb" }) { fixture in
            let other = try await fixture.window(on: "archive")
            let model = try #require(other.dataSourcePasswordChange(of: "app", presenter: nil))
            await model.prepare()
            model.password = "new"
            model.confirmation = "new"
            await model.apply()
            #expect(model.isFinished)
            #expect(fixture.server.passwords == ["shop": "new", "archive": "new"])
        }
    }

    @Test("The assistant of another database has conversations of its own, also in the same window")
    func conversations() async throws {
        try await with { fixture in
            let profileID = fixture.profile.id
            let kept = UUID(), now = Date(timeIntervalSince1970: 1_766_400_000)
            // The key of earlier versions.
            try fixture.store.saveAIThread(AIThreadRecord(
                id: kept, dialect: "postgres", connectionKey: profileID.uuidString, title: "Test orders", createdAt: now, updatedAt: now
            ))
            _ = try await fixture.store.appendAITurnAsync(
                threadID: kept,
                messages: [AIMessageRecord(threadID: kept, seq: 0, role: "user", content: "delete the test orders", createdAt: now)],
                titleIfUntitled: "Test orders", updatedAt: now
            )
            let offline = try #require(URL(string: "https://example.invalid"))
            let controller = AIPanelController(
                license: LicenseManager(client: LicenseClient(baseURL: offline)), backendURL: offline, store: fixture.store
            )
            controller.useOfflineAccount()
            let other = try await fixture.window(on: "archive")

            @MainActor func bind(_ window: WorkspaceViewModel) {
                controller.bind(
                    session: window.session, catalog: nil, objects: [], profileID: profileID,
                    database: window.databaseWorkspaceTarget?.database
                )
            }
            // Binding opens the latest conversation by itself.
            bind(fixture.own)
            try await until { @MainActor in controller.transcript.map(\.text) == ["delete the test orders"] }
            bind(other)
            await controller.refreshThreads(autoLoadLatest: true)
            #expect(controller.threads.isEmpty && controller.transcript.isEmpty)
            #expect(controller.aiSession?.currentConnectionKey == "\(profileID.uuidString)/archive")
            bind(fixture.own)
            try await until { @MainActor in controller.transcript.map(\.text) == ["delete the test orders"] }
        }
    }
}
