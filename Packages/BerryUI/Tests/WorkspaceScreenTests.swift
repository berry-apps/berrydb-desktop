import AppKit
import BerryAI
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import BerryLicense
import BerryStore
import SwiftUI
import Testing

@testable import BerryUI

/// The list of screens is shared by the whole process, so each test registers
/// ids of its own. `DriverRegistry` is shared too, so these run one after
/// another.
@MainActor
@Suite("Workspace screens", .serialized)
struct WorkspaceScreenTests {
    /// What a sample screen was asked to do.
    @MainActor
    private final class Calls {
        var opened = 0
        var license: LicenseManager?
        var close: (() -> Void)?
    }

    private func sample(
        id: String, title: String = "Sample", menu: WorkspaceScreen.Menu = .database, isEnabled: Bool = true, _ calls: Calls = Calls()
    ) -> WorkspaceScreen {
        WorkspaceScreen(
            id: id, title: title, systemImage: "star", menu: menu,
            isEnabled: { _ in isEnabled },
            onOpen: { _ in calls.opened += 1 },
            facts: { _ in ["A sample.", "It has 3 parts."] },
            content: { _, license, close in
                calls.license = license
                calls.close = close
                return AnyView(Text(verbatim: title))
            }
        )
    }

    private func makeLicense() throws -> LicenseManager {
        let service = try #require(URL(string: "https://example.invalid"))
        return LicenseManager(client: LicenseClient(baseURL: service))
    }

    private func close(_ window: NSWindow) {
        window.orderOut(nil)
        window.contentViewController = nil
        window.contentView = nil
    }

    // MARK: The list

    @Test func aRegisteredScreenOpensOnce() throws {
        let id = UUID().uuidString, calls = Calls()
        #expect(WorkspaceScreens.register(sample(id: id, calls)))
        #expect(!WorkspaceScreens.register(sample(id: id, title: "Another")))
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.openScreen(id)
        vm.newEditorTab(text: "SELECT 1")
        vm.openScreen(id)
        #expect(vm.tabs.filter { $0.id == "tool:\(id)" }.count == 1)
        #expect(vm.activeTab?.title == "Sample" && vm.activeTab?.systemImage == "star")
        #expect(calls.opened == 1)

        vm.closeTab(id: "tool:\(id)")
        #expect(vm.tab(for: "tool:\(id)") == nil)
        vm.openScreen(id)
        #expect(calls.opened == 2)
    }

    /// Their tabs would have one id.
    @Test func theIDOfAToolIsTaken() {
        for kind in WorkspaceToolKind.allCases { #expect(!WorkspaceScreens.register(sample(id: kind.rawValue))) }
        for id in ["schemaBaseline", "routines", "access-compare"] { #expect(!WorkspaceScreens.register(sample(id: id))) }
    }

    @Test func anIDWithOtherCharactersIsRefused() {
        for id in ["", "a b", "a\"b", "a\\b", "a\n", "é", "a:b"] {
            #expect(!WorkspaceScreens.register(sample(id: id)), "\(id)")
        }
        #expect(WorkspaceScreens.register(sample(id: "a-b_c.\(UUID().uuidString)")))
    }

    @Test func anUnknownScreenOpensNothing() throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.openScreen("none")
        #expect(vm.tabs.isEmpty && vm.activeTabID == nil)
    }

    // MARK: Schema Baseline

    @Test func theBaselineKeepsItsTabID() throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.openScreen("schemaBaseline")
        #expect(vm.activeTabID == "tool:schemaBaseline")
        #expect(vm.activeTab?.title == "Schema Baseline" && vm.activeTab?.systemImage == "pin")
        #expect(vm.activeTab?.staysInMainWindow == true)
        #expect(vm.schemaBaselineScreen != nil)
        vm.closeTab(id: "tool:schemaBaseline")
        #expect(vm.schemaBaselineScreen == nil)
    }

    @Test func theBaselineKeepsItsPlaceInMenuAndPalette() throws {
        #expect(WorkspaceScreens.listed(in: .database).first?.menuTitle == "Schema Baseline…")
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let (workspace, window) = try WorkspacePanes.open(vm)
        defer { close(window) }
        let entries = CommandPaletteEntries.build(from: workspace.menuActions)
        let place = try #require(entries.firstIndex { $0.action == "schema_baseline" })
        #expect(entries[place].title == "Schema Baseline…")
        #expect(entries[place].subtitle == "What changed since the schema was pinned")
        #expect(!entries[place].isEnabled, "There is no connection.")
        #expect(entries[place - 1].action == "compare_schemas")
    }

    // MARK: Routines

    @Test func theRoutinesAreListedBesideTheBaseline() throws {
        #expect(WorkspaceScreens.listed(in: .database).prefix(2).map(\.menuTitle) == ["Schema Baseline…", "Routines…"])
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let (workspace, window) = try WorkspacePanes.open(vm)
        defer { close(window) }
        let entries = CommandPaletteEntries.build(from: workspace.menuActions)
        let entry = try #require(entries.first { $0.action == "routines" })
        #expect(entry.title == "Routines…" && entry.subtitle == "Functions, procedures and triggers, and the tables they use")
        #expect(!entry.isEnabled, "There is no connection.")
    }

    /// It opens its own connections, so none has to be open.
    @Test func usersAreComparedWithoutAConnection() throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let (workspace, window) = try WorkspacePanes.open(vm)
        defer { close(window) }
        let entries = CommandPaletteEntries.build(from: workspace.menuActions)
        let entry = try #require(entries.first { $0.action == "compare_users" })
        #expect(entry.title == "Compare Users and Privileges…" && entry.subtitle == "What the accounts of two servers may do")
        #expect(entry.isEnabled)
    }

    @Test func closingTheRoutinesForgetsTheFilter() throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.openScreen("routines")
        #expect(vm.activeTab?.title == "Routines" && vm.activeTab?.staysInMainWindow == true)
        vm.routinesModel.show(table: TableRef(database: "shop", name: "orders"))
        vm.closeTab(id: "tool:routines")
        #expect(vm.routinesModel.filter == .all)
    }

    // MARK: Menu, palette and assistant

    @Test func aRegisteredScreenIsInMenuAndPalette() throws {
        let id = UUID().uuidString, other = UUID().uuidString
        WorkspaceScreens.register(sample(id: id, title: "Sample \(id)"))
        WorkspaceScreens.register(sample(id: other, title: "Sample \(other)", menu: .intelligence, isEnabled: false))
        #expect(WorkspaceScreens.listed(in: .database).contains { $0.id == id && $0.menuTitle == "Sample \(id)" })
        #expect(!WorkspaceScreens.listed(in: .database).contains { $0.id == other })
        #expect(WorkspaceScreens.listed(in: .intelligence).contains { $0.id == other && $0.menuTitle == "Sample \(other)" })

        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let (workspace, window) = try WorkspacePanes.open(vm)
        defer { close(window) }
        let entries = CommandPaletteEntries.build(from: workspace.menuActions)
        let entry = try #require(entries.first { $0.title == "Sample \(id)" })
        #expect(entry.isEnabled && entry.subtitle == "Database")
        #expect(entries.first { $0.title == "Sample \(other)" }?.isEnabled == false)
        entry.perform()
        #expect(vm.activeTabID == "tool:\(id)")
    }

    @Test func twoScreensOfOneTitleAreTwoRowsOfThePalette() throws {
        let ids = [UUID().uuidString, UUID().uuidString]
        for id in ids { WorkspaceScreens.register(sample(id: id, title: "History")) }
        let (workspace, window) = try WorkspacePanes.open(try WorkspaceViewModel(storePath: ":memory:"))
        defer { close(window) }
        let rows = CommandPaletteEntries.build(from: workspace.menuActions).map(\.id)
        #expect(ids.allSatisfy { rows.contains("screen_\($0)") })
        #expect(Set(rows).count == rows.count)
    }

    /// The menu leaves its screens out then, so the palette does not offer them.
    @Test func aScreenOfTheIntelligenceMenuIsOfferedOnlyWithThatFeature() throws {
        let screens = [WorkspaceScreen.Menu.database, .intelligence].map { sample(id: UUID().uuidString, menu: $0) }
        for screen in screens { WorkspaceScreens.register(screen) }
        let (workspace, window) = try WorkspacePanes.open(try WorkspaceViewModel(storePath: ":memory:"))
        defer { close(window) }
        var actions = workspace.menuActions
        for isUnlocked in [true, false] {
            actions.hasIntelligence = isUnlocked
            #expect(screens.map(actions.offers) == [true, isUnlocked])
            let entries = CommandPaletteEntries.build(from: actions)
            #expect(screens.map { screen in entries.first { $0.action == screen.action }?.isEnabled } == [true, isUnlocked])
        }
    }

    @Test func theAssistantIsToldTheFactsOfAScreen() throws {
        let id = UUID().uuidString
        WorkspaceScreens.register(sample(id: id))
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.openScreen(id)
        let answer = try #require(vm.read(TabRequest(), TabAccess()))
        #expect(answer.kind == "tool")
        #expect(answer.facts.contains("A sample.") && answer.facts.contains("It has 3 parts."))
        #expect(!vm.hasAskableTab)
        let tab = try #require(vm.activeTab)
        #expect(!vm.hasUnsavedChanges(tab))
    }

    // MARK: Windows

    @Test func aPaneShowsTheScreenAndItsCloseClosesTheTab() async throws {
        let id = UUID().uuidString, calls = Calls()
        WorkspaceScreens.register(sample(id: id, calls))
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.openScreen(id)
        let (_, window) = try WorkspacePanes.open(vm)
        defer { close(window) }
        try await until { @MainActor in calls.close != nil }
        calls.close?()
        #expect(vm.tabs.isEmpty)
    }

    @Test func aWindowOfItsOwnShowsTheScreenWithTheLicenseOfTheWorkspace() async throws {
        let id = UUID().uuidString, calls = Calls()
        WorkspaceScreens.register(sample(id: id, calls))
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let license = try makeLicense()
        vm.license = license
        vm.openScreen(id)
        #expect(vm.activeTab?.staysInMainWindow == false)
        let tab = vm.detachTab("tool:\(id)")
        let window = WorkspacePanes.openWindow(DetachedTabWindow(target: vm.detachedTarget(tab)), size: DetachedTabWindow.minimumSize)
        defer { close(window) }
        try await until { @MainActor in calls.close != nil }
        #expect(calls.license === license)

        // It is brought to the front rather than opened a second time.
        var shown: [String] = []
        vm.showDetachedTab = { shown.append($0) }
        vm.openScreen(id)
        #expect(shown == [tab] && calls.opened == 1 && vm.groups.isEmpty)

        calls.close?()
        #expect(vm.tab(for: tab) == nil && vm.detachedTabIDs.isEmpty)
    }

    private final class TabWindow: NSWindow {
        var hasKeyboard = false
        var shownSheet: NSWindow?
        override var isKeyWindow: Bool { hasKeyboard }
        override var sheets: [NSWindow] { shownSheet.map { [$0] } ?? [] }
    }

    private func makeTabWindow(hasKeyboard: Bool) -> TabWindow {
        let window = TabWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.hasKeyboard = hasKeyboard
        return window
    }

    @Test func aFailedRevealIsReportedInTheWindowItWasAskedIn() throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let ids = [UUID().uuidString, UUID().uuidString]
        let windows = [makeTabWindow(hasKeyboard: false), makeTabWindow(hasKeyboard: false)]
        for (id, window) in zip(ids, windows) {
            WorkspaceScreens.register(sample(id: id))
            vm.openScreen(id)
            vm.detachedWindows.add(window, of: vm.detachTab("tool:\(id)"))
        }
        let gone = SchemaObjectKey(database: nil, name: "gone", kind: "table")
        vm.reveal(gone)
        #expect(vm.quickActionError != nil && vm.quickActionErrorPlace == nil)

        for (id, window) in zip(ids, windows) {
            // The keyboard is in a sheet of that window.
            window.shownSheet = makeTabWindow(hasKeyboard: true)
            vm.reveal(gone)
            #expect(vm.quickActionErrorPlace == "tool:\(id)")
            window.shownSheet = nil
        }
        // The main window shows it once the other one is closed.
        vm.closeDetachedTab("tool:\(ids[1])")
        #expect(vm.quickActionErrorPlace == nil)
    }

    @Test func theSheetForTheSchemasOpensOverTheWindowItWasAskedIn() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("screens-\(UUID().uuidString).sqlite")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let profile = ConnectionProfile(driverID: "sqlite", name: "Shop", filePath: file.path)
        await vm.connect(profile: profile)
        defer { vm.disconnect() }
        vm.schemaPanel.perform(.chooseSchemas)
        #expect(vm.schemaScope?.id == profile.id && vm.schemaScopePlace == nil)

        let id = UUID().uuidString
        WorkspaceScreens.register(sample(id: id))
        vm.openScreen(id)
        let window = makeTabWindow(hasKeyboard: true)
        vm.detachedWindows.add(window, of: vm.detachTab("tool:\(id)"))
        vm.schemaPanel.perform(.chooseSchemas)
        #expect(vm.schemaScope?.id == profile.id && vm.schemaScopePlace == "tool:\(id)")
        // The main window shows it once the other one is closed.
        vm.closeDetachedTab("tool:\(id)")
        #expect(vm.schemaScopePlace == nil)
    }

    @Test func aTableRevealedFromAWindowOfItsOwnOpensBesideIt() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("screens-\(UUID().uuidString).sqlite")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        await vm.connect(profile: ConnectionProfile(driverID: "sqlite", name: "Shop", filePath: file.path))
        defer { vm.disconnect() }
        let session = try #require(vm.session)
        for try await _ in session.connection.execute("CREATE TABLE orders (id INTEGER PRIMARY KEY)") {}
        try await vm.refreshObjects()

        let id = UUID().uuidString
        WorkspaceScreens.register(sample(id: id))
        vm.openScreen(id)
        let screen = vm.detachTab("tool:\(id)")
        let window = makeTabWindow(hasKeyboard: true)
        vm.detachedWindows.add(window, of: screen)
        var shown: [String] = []
        vm.showDetachedTab = { shown.append($0) }

        vm.reveal(SchemaObjectKey(database: nil, name: "orders", kind: "table"))
        let orders = try #require(vm.objects.first { $0.name == "orders" })
        let table = WorkspaceTab.tableID(of: orders)
        #expect(shown == [table] && vm.detachedTabIDs == [screen, table])
        #expect(!vm.groups.contains { $0.tabIDs.contains(table) })
    }
}
