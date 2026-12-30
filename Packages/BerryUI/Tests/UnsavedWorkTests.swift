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
import Testing

@testable import BerryCore
@testable import BerryUI

/// A workspace with a store of its own and saved connections to empty SQLite
/// files. No Keychain: the profiles hold no secrets.
@MainActor
struct UnsavedWorkFixture {
    let folder: URL
    let workspace: WorkspaceViewModel

    static func with(sealKeys: MCPAccessKeyStore? = nil, _ body: (UnsavedWorkFixture) async throws -> Void) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-unsaved-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = try WorkspaceViewModel(storePath: folder.appendingPathComponent("store.sqlite").path, sealKeys: sealKeys)
        workspace.secretReader = { _, _ in nil }
        try await body(UnsavedWorkFixture(folder: folder, workspace: workspace))
        workspace.disconnect()
    }

    func profile(_ name: String) async throws -> ConnectionProfile {
        let profile = ConnectionProfile(driverID: DriverID.sqlite.rawValue, name: name, filePath: try await file(name))
        workspace.save(profile: profile, secrets: ConnectionSecrets())
        return try #require(workspace.profiles.first { $0.id == profile.id })
    }

    /// A database with the table `t` and what `sql` makes. Returns its path.
    private func file(_ name: String, _ sql: String = "") async throws -> String {
        let file = folder.appendingPathComponent("\(name).sqlite")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let setup = try await SQLiteDriver().connect(.sqlite(path: file.path))
        for try await _ in setup.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT); " + sql) {}
        await setup.close()
        return file.path
    }

    /// Edits the open connection of `workspace` to lead to another file, with
    /// what `sql` makes in it, and opens it in a second window, which the
    /// caller disconnects. The first one goes on with its file.
    func windowOnEditedConnection(_ sql: String) async throws -> WorkspaceViewModel {
        var edited = try #require(workspace.profiles.first { $0.id == workspace.activeProfileID })
        // As the connection window does: the bookmark opens the first file.
        (edited.filePath, edited.fileBookmark) = (try await file("edited", sql), nil)
        workspace.save(profile: edited, secrets: ConnectionSecrets())
        return try await window(on: edited)
    }

    /// A second window on `profile`, which the caller disconnects.
    func window(on profile: ConnectionProfile) async throws -> WorkspaceViewModel {
        let window = try WorkspaceViewModel(storePath: folder.appendingPathComponent("store.sqlite").path)
        window.secretReader = { _, _ in nil }
        window.annotationQuestions = workspace.annotationQuestions
        await window.connect(profile: profile)
        try #require(window.session != nil, "\(window.errorMessage ?? "no session")")
        return window
    }

    /// What another connection finds in the table.
    func names(in profile: ConnectionProfile) async throws -> [BerryValue] {
        let other = try await SQLiteDriver().connect(.sqlite(path: try #require(profile.filePath)))
        var names: [BerryValue] = []
        for try await event in other.execute("SELECT name FROM t ORDER BY id") {
            if case .rows(let rows) = event { names += rows.map { $0[0] } }
        }
        await other.close()
        return names
    }

    func connect(_ profile: ConnectionProfile) async throws {
        await workspace.connect(profile: profile)
        try #require(workspace.session != nil, "\(workspace.errorMessage ?? "no session")")
    }

    func newEditor(typing text: String) throws -> EditorDocument {
        workspace.newEditorTab()
        guard case .editor(let document) = workspace.activeTab else {
            throw DriverError.unsupported("no editor tab opened")
        }
        document.text = text
        return document
    }

    /// Closes the main window and brings it back. The workspace does not hold
    /// on to it, so the caller does, and closes it.
    func mainWindowShownAgain() async -> NSWindow {
        let window = await closedMainWindow()
        workspace.bringWindowToFront()
        return window
    }

    /// Closes the main window, which the caller holds on to and closes.
    func closedMainWindow() async -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true
        )
        window.isReleasedWhenClosed = false
        workspace.window = window
        workspace.closeWorkspace()
        await workspace.closingGraphWork?.value
        return window
    }

    var openTexts: [String] { editors(in: workspace).map { $0.text } }

    func editors(in window: WorkspaceViewModel) -> [EditorDocument] {
        window.tabs.compactMap { tab in
            if case .editor(let document) = tab { document } else { nil }
        }
    }
}

/// The store brings an editor's text back on the next connect, so it has to
/// hold the last keystroke, under the connection the tab belongs to.
@MainActor
@Suite("Editor text across connections", .serialized)
struct EditorTextAcrossConnectionsTests {
    /// The editor saves 800 ms after the last change, and nothing waits for
    /// that before a disconnect.
    @Test func disconnectKeepsTheLastKeystrokes() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            _ = try fixture.newEditor(typing: "SELECT 1;")
            fixture.workspace.disconnect()
            try await fixture.connect(shop)
            #expect(fixture.openTexts == ["SELECT 1;"])
        }
    }

    /// SwiftUI takes the editor off the screen after its tab is gone, and
    /// the view saves once more then.
    @Test func aViewThatLeavesAfterDisconnectDoesNotMoveItsText() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            let document = try fixture.newEditor(typing: "SELECT 1;")
            fixture.workspace.disconnect()
            fixture.workspace.persistEditor(document)
            try await fixture.connect(shop)
            #expect(fixture.openTexts == ["SELECT 1;"])
        }
    }

    @Test func switchingLeavesTheTextWithItsConnection() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let shop = try await fixture.profile("shop")
            let blog = try await fixture.profile("blog")
            try await fixture.connect(shop)
            let document = try fixture.newEditor(typing: "SELECT 'shop';")
            try await fixture.connect(blog)
            fixture.workspace.persistEditor(document)
            try await fixture.connect(blog)
            #expect(fixture.openTexts.isEmpty)
            try await fixture.connect(shop)
            #expect(fixture.openTexts == ["SELECT 'shop';"])
        }
    }

    @Test func aClosedTabStaysClosed() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            let document = try fixture.newEditor(typing: "SELECT 1;")
            fixture.workspace.closeTab(id: try #require(fixture.workspace.activeTabID))
            fixture.workspace.persistEditor(document)
            try await fixture.connect(shop)
            #expect(fixture.openTexts.isEmpty)
        }
    }

    // MARK: - A main window that comes back

    /// Both windows would save it over each other.
    @Test func aTextOfAMainWindowShownAgainIsNotOpenedInAnotherWindow() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace, shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            _ = try fixture.newEditor(typing: "SELECT 1;")
            _ = try fixture.newEditor(typing: "SELECT 2;")
            workspace.detachTab(try #require(workspace.activeTabID))
            let window = await fixture.mainWindowShownAgain()
            defer { window.close() }

            let second = try await fixture.window(on: shop)
            #expect(second.tabs.isEmpty)
            #expect(fixture.openTexts == ["SELECT 1;", "SELECT 2;"])

            // Once that window is closed again, its text can open elsewhere.
            workspace.closeWorkspace()
            await workspace.closingGraphWork?.value
            let third = try await fixture.window(on: shop)
            let opened = fixture.editors(in: third).map { $0.text }
            #expect(opened == ["SELECT 1;"])
            second.disconnect()
            third.disconnect()
        }
    }

    /// A text that another window opened meanwhile belongs to that one, also
    /// after it closed.
    @Test(arguments: [true, false])
    func aMainWindowComesBackWithoutATextThatAnotherWindowOpened(isStillOpen: Bool) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace, shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            workspace.select(try #require(workspace.objects.first { $0.name == "t" }))
            let table = try #require(workspace.activeTabID)
            let before = try fixture.newEditor(typing: "SELECT 1;"), id = try #require(workspace.activeTabID)
            _ = try fixture.newEditor(typing: "SELECT 2;")
            let apart = try #require(workspace.activeTabID)
            workspace.detachTab(apart)
            workspace.activeTabID = id
            let window = await fixture.closedMainWindow()
            defer { window.close() }

            let second = try await fixture.window(on: shop)
            let taken = try #require(fixture.editors(in: second).first)
            #expect(taken.id == before.id && second.tabs.count == 1)
            taken.text = "SELECT 10;"
            #expect(second.persistEditor(taken))
            if !isStillOpen {
                second.closeWorkspace()
                await second.closingGraphWork?.value
            }

            workspace.bringWindowToFront()
            #expect(workspace.tabs.map(\.id) == [table, apart])
            #expect(workspace.groups.map(\.tabIDs) == [[table]] && workspace.activeTabID == table)
            // Its view leaves the screen and saves once more.
            #expect(!workspace.persistEditor(before))
            let stored = try #require(workspace.store).editorSessions(profileID: shop.id).first { $0.id == before.id }
            #expect(stored?.text == "SELECT 10;")
            second.disconnect()
        }
    }

    /// Another window would open the older text, or leave a statement that
    /// nobody can stop.
    @Test(arguments: [true, false])
    func aClosedMainWindowKeepsAnEditorThatTheStoreCannotReplace(isRunning: Bool) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace, shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            let slow = "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 50000000) SELECT count(*) FROM c;"
            let document = try fixture.newEditor(typing: slow)
            #expect(workspace.persistEditor(document))
            _ = try fixture.newEditor(typing: "SELECT 2;")
            workspace.detachTab(try #require(workspace.activeTabID))
            // Too long for the store.
            if !isRunning { document.text = String(repeating: "-", count: 600 * 1024) }
            let window = await fixture.closedMainWindow()
            defer { window.close() }
            if isRunning { document.run(.all, on: try #require(workspace.session), presenter: nil) }

            let second = try await fixture.window(on: shop)
            #expect(second.tabs.isEmpty)
            #expect(fixture.editors(in: workspace).contains { $0 === document })
            document.cancel()
            second.disconnect()
        }
    }
}

/// What closing a tab would take with it.
@MainActor
@Suite("Unsaved work in tabs", .serialized, .oneKeyboard)
struct UnsavedTabsTests {
    /// Closing a tab deletes its stored text, which for a tab brought back
    /// from the store is the only copy.
    @Test func aRestoredEditorIsUnsaved() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            _ = try fixture.newEditor(typing: "SELECT 1;")
            try await fixture.connect(shop)
            #expect(fixture.workspace.hasUnsavedChanges(try #require(fixture.workspace.tabs.first)))
        }
    }

    /// Pressing ⌘S and closing the tab must not ask about the saved text.
    @Test func aSavedQueryIsNotUnsaved() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            let document = try fixture.newEditor(typing: "SELECT 1;")
            let tab = WorkspaceTab.editor(document)
            #expect(fixture.workspace.hasUnsavedChanges(tab))
            fixture.workspace.saveSavedQuery(name: "one", sql: document.text, folder: nil, global: false)
            #expect(!fixture.workspace.hasUnsavedChanges(tab))
            document.text = "SELECT 2;"
            #expect(fixture.workspace.hasUnsavedChanges(tab))
            #expect(fixture.workspace.updateLinkedSavedQuery())
            #expect(!fixture.workspace.hasUnsavedChanges(tab))
        }
    }

    @Test func textOfTheOtherQueryTabsIsUnsaved() throws {
        let store = TemporaryStoreFile()
        defer { store.remove() }
        let workspace = try WorkspaceViewModel(storePath: store.path)
        workspace.newMongoShellTab()
        workspace.newQdrantQueryTab()
        workspace.newElasticsearchQueryTab()
        #expect(workspace.tabs.filter(workspace.hasUnsavedChanges).isEmpty)
        for tab in workspace.tabs {
            switch tab {
            case .mongoShell(let state): state.text = "db.users.find({});"
            case .qdrantQuery(let state): state.collection = "users"
            case .elasticsearchQuery(let state): state.rawJSON = #"{"index": "users"}"#
            default: break
            }
        }
        #expect(workspace.tabs.filter(workspace.hasUnsavedChanges).count == 3)
    }

    /// An artifact keeps the text when the tab is closed.
    @Test func aRestoredArtifactIsNotUnsaved() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            _ = try fixture.newEditor(typing: "SELECT 1;")
            _ = try #require(fixture.workspace.saveArtifact(title: "one"))
            try await fixture.connect(shop)
            #expect(!fixture.workspace.hasUnsavedChanges(try #require(fixture.workspace.tabs.first)))
        }
    }

    /// The artifact has the mask in place of the password, so the tab holds
    /// what nothing else does. Opened again, the statement is refused before
    /// it is sent, like one from the history.
    @Test func anArtifactKeepsNoPassword() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            let typed = "ALTER ROLE a PASSWORD 'hunter2'"
            let document = try fixture.newEditor(typing: typed)
            let artifact = try #require(workspace.saveArtifact(title: "role"))
            let kept = "ALTER ROLE a PASSWORD '\(SQLSecretRedactor.mask)'"
            #expect(try workspace.store?.artifactVersions(artifactID: artifact.id).map(\.payload) == [kept])
            #expect(document.text == typed && workspace.hasUnsavedChanges(.editor(document)))

            workspace.closeTab(id: try #require(workspace.activeTabID))
            workspace.openArtifact(id: artifact.id)
            guard case .editor(let opened) = workspace.activeTab else {
                Issue.record("the artifact did not open")
                return
            }
            #expect(opened.text == kept)
            opened.run(.all, on: try #require(workspace.session))
            while opened.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
            let refusal = QueryFailure(DriverError.passwordMasked).message
            #expect(opened.results.last?.failure?.message == refusal)
        }
    }

    /// Edit Table reads the table anew each time, so a designer that is open
    /// without edits must not keep the table as it was.
    @Test func anUneditedDesignerTakesTheTableAsItIsNow() throws {
        let store = TemporaryStoreFile()
        defer { store.remove() }
        let workspace = try WorkspaceViewModel(storePath: store.path)
        func columns() throws -> [String] {
            guard case .alterTable(let draft) = workspace.activeTab else {
                throw DriverError.unsupported("no designer opened")
            }
            return draft.design.columns.map(\.name)
        }
        workspace.openAlterTable(TableDesign(name: "users", columns: [ColumnDesign(name: "email")]))
        let changed = TableDesign(name: "users", columns: [ColumnDesign(name: "email"), ColumnDesign(name: "age")])
        workspace.openAlterTable(changed)
        #expect(try columns() == ["email", "age"])

        guard case .alterTable(let draft) = workspace.activeTab else { return }
        draft.design.columns[0].name = "mail"
        workspace.openAlterTable(changed)
        #expect(try columns() == ["mail", "age"])
        #expect(workspace.tabs.count == 1)
    }

    /// A run from the form writes the query anew, which nobody typed.
    @Test func aRunFromTheFormIsNoEdit() {
        let state = QdrantQueryTabState(title: "users", rawJSON: #"{"collection":"users"}"#)
        state.syncFormToJSON()
        #expect(!state.isDirty)
        state.payloadFilterText = #"{"lang": "vi"}"#
        #expect(state.isDirty)
    }

    /// The JSON follows the form only on a run or a change of mode.
    @Test func savingAQdrantFormSavesWhatItShows() throws {
        let store = TemporaryStoreFile()
        defer { store.remove() }
        let workspace = try WorkspaceViewModel(storePath: store.path)
        workspace.newQdrantQueryTab(title: "scroll")
        guard case .qdrantQuery(let state) = workspace.activeTab else {
            Issue.record("no query tab opened")
            return
        }
        state.collection = "users"
        workspace.saveActiveQdrantQuery()
        let saved = try #require(workspace.loadSavedQueries().first)
        #expect(try QdrantQueryScript.parse(saved.sql).collection == "users")
        #expect(!state.isDirty)
    }

    /// A row that was added and left empty is nothing to lose.
    @Test func emptyRowsAreNoEditOfATable() {
        let draft = TableDesignDraft(TableDesign(name: "users", columns: [ColumnDesign(name: "email")]))
        draft.design.columns.append(ColumnDesign())
        draft.design.indexes.append(IndexDesign())
        draft.design.foreignKeys.append(ForeignKeyDesign())
        #expect(!draft.hasEdits)
        draft.design.columns[1].name = "age"
        #expect(draft.hasEdits)
    }

    /// Bringing another tab to the front removes the designer from the
    /// screen; its edits must still be there when it comes back.
    @Test func anEditedTableDesignSurvivesATabSwitch() async throws {
        let store = TemporaryStoreFile()
        defer { store.remove() }
        let workspace = try WorkspaceViewModel(storePath: store.path)
        workspace.openAlterTable(TableDesign(name: "users", columns: [ColumnDesign(name: "email")]))
        let users = try #require(workspace.activeTabID)
        let host = NSHostingView(rootView: DesignerPane(viewModel: workspace))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }

        let field = try await self.field(showing: "email", in: host)
        window.makeFirstResponder(field)
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText("mail", replacementRange: editor.selectedRange())
        window.makeFirstResponder(nil)
        _ = try await self.field(showing: "mail", in: host)
        #expect(workspace.hasUnsavedChanges(try #require(workspace.tab(for: users))))

        workspace.openAlterTable(TableDesign(name: "orders", columns: [ColumnDesign(name: "total")]))
        _ = try await self.field(showing: "total", in: host)
        workspace.activeTabID = users
        _ = try await self.field(showing: "mail", in: host)
    }

    private struct DesignerPane: View {
        let viewModel: WorkspaceViewModel

        var body: some View {
            if case .alterTable(let draft) = viewModel.tab(for: viewModel.activeTabID ?? "") {
                AlterTableTabView(viewModel: viewModel, draft: draft, onClose: {})
            }
        }
    }

    private func field(showing text: String, in host: NSView) async throws -> NSTextField {
        func find(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable, field.stringValue == text { return field }
            return view.subviews.lazy.compactMap(find).first
        }
        for _ in 0..<7_500 {
            host.layoutSubtreeIfNeeded()
            if let field = find(host) { return field }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try #require(find(host), "no field shows \(text)")
    }
}

/// When the question comes, what it names and what each answer does.
@MainActor
@Suite("Question about unsaved work", .serialized, .oneKeyboard)
struct UnsavedWorkQuestionTests {
    /// Answers in place of a person and keeps what was asked.
    @MainActor
    final class Asked {
        var works: [UnsavedWork] = []
        var answer = UnsavedWork.Answer.cancel

        func ask(_ work: UnsavedWork, _ window: NSWindow?, _ reply: @escaping @MainActor (UnsavedWork.Answer) -> Void) {
            works.append(work)
            reply(answer)
        }
    }

    private func listening(to workspace: WorkspaceViewModel) -> Asked {
        let asked = Asked()
        workspace.askAboutUnsavedWork = asked.ask
        return asked
    }

    /// One staged row in `t`, one text in a file and one edited design.
    private func makeUnsavedWork(in fixture: UnsavedWorkFixture) async throws -> URL {
        let workspace = fixture.workspace
        workspace.select(try #require(workspace.objects.first { $0.name == "t" }))
        guard case .table(let state) = workspace.activeTab else {
            throw DriverError.unsupported("no table tab opened")
        }
        await state.buffer.waitUntilFinished()
        state.pasteRows("2\tb")
        let file = fixture.folder.appendingPathComponent("report.sql")
        try "SELECT 1;".write(to: file, atomically: true, encoding: .utf8)
        let document = try #require(try await workspace.openSQLFile(at: file))
        document.text = "SELECT 2;"
        workspace.openAlterTable(TableDesign(name: "users", columns: [ColumnDesign(name: "email")]))
        guard case .alterTable(let draft) = workspace.activeTab else {
            throw DriverError.unsupported("no designer opened")
        }
        draft.design.columns[0].name = "mail"
        return file
    }

    private static let expected: [UnsavedWork.Item] = [
        .rowChanges(count: 1, in: "t"), .text(of: "report.sql"), .tableDesign(of: "users"),
    ]

    @Test func nothingToLoseAsksNothing() async throws {
        try await UnsavedWorkFixture.with { fixture in
            try await fixture.connect(try await fixture.profile("shop"))
            let asked = listening(to: fixture.workspace)
            _ = try fixture.newEditor(typing: "SELECT 1;")
            var ran = 0
            // The store gives this text back on the next connect.
            for step in [UnsavedWork.Step.disconnecting, .connecting, .reconnecting, .closingWindow] {
                fixture.workspace.confirmingUnsavedWork(before: step) { ran += 1 }
            }
            #expect(ran == 4)
            #expect(asked.works.isEmpty)
            // Closing the tab, or deleting the connection, deletes it.
            fixture.workspace.confirmingUnsavedWork(before: .closingTabs) { ran += 1 }
            fixture.workspace.confirmingUnsavedWork(before: .deletingConnection("shop")) { ran += 1 }
            #expect(ran == 4)
            #expect(asked.works.count == 2)
        }
    }

    @Test func oneQuestionNamesAllThatIsLost() async throws {
        try await UnsavedWorkFixture.with { fixture in
            try await fixture.connect(try await fixture.profile("shop"))
            _ = try await makeUnsavedWork(in: fixture)
            let asked = listening(to: fixture.workspace)
            fixture.workspace.confirmingUnsavedWork(before: .disconnecting) { fixture.workspace.disconnect() }
            #expect(asked.works.map(\.items) == [Self.expected])
            #expect(asked.works.first?.save == nil)
            #expect(fixture.workspace.session != nil)
            #expect(fixture.workspace.tabs.count == 3)

            asked.answer = .discard
            fixture.workspace.confirmingUnsavedWork(before: .disconnecting) { fixture.workspace.disconnect() }
            #expect(fixture.workspace.session == nil)
            #expect(fixture.workspace.tabs.isEmpty)
        }
    }

    @Test func connectingAsksBeforeTheOldConnectionGoes() async throws {
        try await UnsavedWorkFixture.with { fixture in
            try await fixture.connect(try await fixture.profile("shop"))
            _ = try await makeUnsavedWork(in: fixture)
            let asked = listening(to: fixture.workspace)
            let connects = ConnectCount()
            fixture.workspace.confirmingConnect { connects.value += 1 }
            await Task.yield()
            #expect(asked.works.map(\.items) == [Self.expected])
            #expect(connects.value == 0)
            #expect(!fixture.workspace.isConnecting)

            asked.answer = .discard
            fixture.workspace.confirmingConnect { connects.value += 1 }
            try await until { await connects.value == 1 }
            // This one never finished, so the next is refused without a
            // question.
            fixture.workspace.confirmingConnect { connects.value += 1 }
            #expect(asked.works.count == 2)
        }
    }

    /// Reload, sort, filter and a jump to the table all read its rows again.
    @Test func readingRowsAgainAsksAboutStagedOnes() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            let session = try #require(workspace.session)
            let table = try #require(workspace.objects.first { $0.name == "t" })
            workspace.select(table)
            guard case .table(let state) = workspace.activeTab else {
                Issue.record("no table tab opened")
                return
            }
            await state.buffer.waitUntilFinished()
            let asked = listening(to: workspace)
            workspace.confirmingReread(of: .table(state)) { state.reload(session: session) }
            #expect(asked.works.isEmpty)
            await state.buffer.waitUntilFinished()

            state.pasteRows("2\tb")
            let key = ForeignKeyInfo(column: "t_id", referencedTable: "t", referencedColumn: "id")
            let rereads: [@MainActor () -> Void] = [
                { workspace.confirmingReread(of: .table(state)) { state.reload(session: session) } },
                { workspace.confirmingReread(of: .table(state)) { state.sort(by: "name", ascending: false, session: session) } },
                { workspace.jumpToReference(key, value: .int(1), from: table) },
            ]
            for reread in rereads { reread() }
            #expect(asked.works.map(\.items) == Array(repeating: [.rowChanges(count: 1, in: "t")], count: 3))
            #expect(state.pendingCount == 1)
            #expect(state.loadedSort == nil && state.filterClause.isEmpty)

            await state.save(on: session)
            try #require(state.pendingCount == 0)
            rereads[0]()
            #expect(asked.works.count == 3)
            await state.buffer.waitUntilFinished()

            state.pasteRows("3\tc")
            asked.answer = .discard
            rereads[1]()
            #expect(state.pendingCount == 0)
            #expect(state.loadedSort?.column == "name")
        }
    }

    /// Its table comes to the front once its rows may be read again.
    @Test func aJumpThatIsCancelledStaysInItsTab() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            let table = try #require(workspace.objects.first { $0.name == "t" })
            workspace.select(table)
            guard case .table(let state) = workspace.activeTab else {
                Issue.record("no table tab opened")
                return
            }
            try await until { await state.canInsert }
            state.pasteRows("2\tb")
            _ = try fixture.newEditor(typing: "")
            let origin = workspace.activeTabID
            workspace.selectedObjectID = nil
            let asked = listening(to: workspace)
            let key = ForeignKeyInfo(column: "t_id", referencedTable: "t", referencedColumn: "id")

            workspace.jumpToReference(key, value: .int(1), from: table)
            #expect(asked.works.count == 1)
            #expect(workspace.activeTabID == origin && workspace.selectedObjectID == nil && state.filterClause.isEmpty)

            asked.answer = .discard
            workspace.jumpToReference(key, value: .int(1), from: table)
            #expect(workspace.activeTabID == WorkspaceTab.table(state).id && workspace.selectedObjectID == table.id)
            #expect(state.pendingCount == 0 && !state.filterClause.isEmpty)
            await state.buffer.waitUntilFinished()
        }
    }

    /// The question stands in one window, and the table can close in another.
    /// One that is still there comes to the window of the jump.
    @Test(arguments: [true, false])
    func aJumpAnsweredLateShowsOnlyATableThatIsThere(isTableClosed: Bool) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            let table = try #require(workspace.objects.first { $0.name == "t" })
            workspace.select(table)
            let target = try #require(workspace.activeTab)
            guard case .table(let state) = target else { throw DriverError.unsupported("no table tab opened") }
            try await until { await state.canInsert }
            state.pasteRows("2\tb")
            _ = try fixture.newEditor(typing: "")
            let origin = try #require(workspace.activeTabID)
            workspace.detachTab(origin)
            workspace.closeWorkspace()
            await workspace.closingGraphWork?.value
            var answer: (@MainActor (UnsavedWork.Answer) -> Void)?
            workspace.askAboutUnsavedWork = { _, _, reply in answer = reply }
            let key = ForeignKeyInfo(column: "t_id", referencedTable: "t", referencedColumn: "id")
            workspace.open(from: origin) { workspace.jumpToReference(key, value: .int(1), from: table) }
            let reply = try #require(answer)

            if isTableClosed { workspace.closeTab(id: target.id) }
            reply(.discard)
            #expect(workspace.detachedTabIDs == (isTableClosed ? [origin] : [origin, target.id]))
            #expect(!workspace.groups.contains { $0.tabIDs.contains(target.id) })
            #expect(state.filterClause.isEmpty == isTableClosed)
            await state.buffer.waitUntilFinished()
            for id in workspace.detachedTabIDs { workspace.closeDetachedTab(id) }
            await workspace.closingGraphWork?.value
        }
    }

    /// The rows an import added are shown once nothing is staged any more.
    @Test func anImportKeepsTheRowsStagedInItsTable() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            let table = try #require(workspace.objects.first { $0.name == "t" })
            workspace.select(table)
            guard case .table(let state) = workspace.activeTab else {
                Issue.record("no table tab opened")
                return
            }
            try await until { await state.canInsert }
            state.discard()
            state.pasteRows("2\tb")
            let outcome = await workspace.runImport(
                records: [CSVParser.Record(line: 1, fields: ["1", "a"])], from: .init(name: "t.csv"), into: table,
                mapping: [.init(csvIndex: 0, tableColumn: "id"), .init(csvIndex: 1, tableColumn: "name")],
                batchSize: 100, presenter: nil
            )
            #expect(outcome.kind == .done)
            #expect(state.pendingCount == 1)
            state.discard()
            await state.buffer.waitUntilFinished()
            #expect(state.buffer.rows == [[.int(1), .text("a")]])
        }
    }

    /// A new run replaces the results, and the rows staged in them. The text
    /// stays, so it is not named.
    @Test func runningAgainAsksAboutRowsStagedInAResult() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            try #require(workspace.session != nil)
            let document = try fixture.newEditor(typing: "SELECT id, name FROM t")
            let asked = listening(to: workspace)
            workspace.runFocusedEditor()
            try await until { let results = await document.results; return await !document.isRunning && !results.isEmpty }
            let result = try #require(document.results.first)
            await result.editing.resolve(sql: result.sql, buffer: result.buffer, objects: workspace.objects, catalog: workspace.catalog)
            result.editing.pasteRows("2\tb")
            try #require(result.editing.pendingCount == 1)
            workspace.runFocusedEditor()
            #expect(asked.works.map(\.items) == [[.rowChanges(count: 1, in: document.title)]])
            #expect(document.results.first?.id == result.id)
            let alert = UnsavedWorkAlert.make(for: asked.works[0], bundle: try ExternalToolFixture.english())
            #expect(alert.messageText == "Replace the results without saving?")
        }
    }

    @Test func anOpenTransactionIsNamed() async throws {
        try await UnsavedWorkFixture.with { fixture in
            try await fixture.connect(try await fixture.profile("shop"))
            let session = try #require(fixture.workspace.session)
            #expect(await fixture.workspace.transaction.begin(session: session))
            #expect(fixture.workspace.unsavedWork(before: .disconnecting).items == [.openTransaction])
            #expect(fixture.workspace.unsavedWork(before: .connecting).items == [.openTransaction])
            #expect(fixture.workspace.unsavedWork(before: .reconnecting).items == [.openTransaction])
            #expect(fixture.workspace.unsavedWork(before: .closingTabs).items.isEmpty)
        }
    }

    /// A tab in a window of its own stays when the workspace's window goes,
    /// and so does what it holds.
    @Test func aTabInItsOwnWindowOutlivesTheWorkspaceWindow() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            _ = try await makeUnsavedWork(in: fixture)
            let session = try #require(workspace.session)
            #expect(await workspace.transaction.begin(session: session))
            let designer = workspace.detachTab(try #require(workspace.activeTabID))
            #expect(workspace.unsavedWork(before: .closingWindow).items == Array(Self.expected.dropLast()))

            workspace.closeWorkspace()
            await workspace.closingGraphWork?.value
            #expect(WorkspaceViewModel.openWorkspaces.contains(workspace))
            #expect(workspace.unsavedWork(before: .quitting).items == [.tableDesign(of: "users"), .openTransaction])
            workspace.closeDetachedTab(designer)
            #expect(!WorkspaceViewModel.openWorkspaces.contains(workspace))
        }
    }

    /// The question says so, and the locks would otherwise stay until the
    /// app quits.
    @Test func closingTheWindowRollsTheTransactionBack() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            let session = try #require(fixture.workspace.session)
            #expect(await fixture.workspace.transaction.begin(session: session))
            for try await _ in session.connection.execute("INSERT INTO t (name) VALUES ('a')") {}
            fixture.workspace.closeWorkspace()
            await fixture.workspace.closingGraphWork?.value

            let other = try await SQLiteDriver().connect(.sqlite(path: try #require(shop.filePath)))
            for try await _ in other.execute("INSERT INTO t (name) VALUES ('b')") {}
            await other.close()
        }
    }

    /// The rollback is refused while an import runs, and nobody can end the
    /// transaction once the window is gone.
    @Test func closingTheWindowEndsATransactionThatAnImportHolds() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            let session = try #require(fixture.workspace.session)
            #expect(await fixture.workspace.transaction.begin(session: session))
            for try await _ in session.connection.execute("INSERT INTO t (name) VALUES ('a')") {}
            let (started, start) = AsyncStream.makeStream(of: Void.self)
            let (released, release) = AsyncStream.makeStream(of: Void.self)
            let running = Task {
                defer { start.finish() }
                _ = try await TransactionScope.run(on: session, options: .init(work: .csvImport)) { _ in
                    start.finish()
                    for await _ in released {}
                    return ((), .commit)
                }
            }
            for await _ in started {}
            fixture.workspace.closeWorkspace()
            await fixture.workspace.closingGraphWork?.value

            let other = try await SQLiteDriver().connect(.sqlite(path: try #require(shop.filePath)))
            for try await _ in other.execute("INSERT INTO t (name) VALUES ('b')") {}
            await other.close()
            release.finish()
            _ = await running.result
            #expect(try await fixture.names(in: shop) == [.text("b")])
        }
    }

    /// Its statements after the rollback would be saved one by one.
    @Test func closingTheWindowStopsTheRestOfAScriptInTheTransaction() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            let session = try #require(fixture.workspace.session)
            #expect(await fixture.workspace.transaction.begin(session: session))
            // The first statement runs until it is stopped, or for a second.
            let document = try fixture.newEditor(typing: """
                INSERT INTO t (name) WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 5000000)
                    SELECT 'first' FROM c WHERE x = 5000000;
                INSERT INTO t (name) VALUES ('second');
                """)
            document.run(.all, on: session, presenter: nil)
            while document.results.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            fixture.workspace.closeWorkspace()
            await fixture.workspace.closingGraphWork?.value
            while document.isRunning { try await Task.sleep(for: .milliseconds(5)) }
            #expect(try await fixture.names(in: shop).isEmpty)
        }
    }

    /// The run of a second editor whose approval comes after the window has
    /// closed. Stopping the first editor's statement makes SQLite undo the
    /// transaction (https://www.sqlite.org/c3ref/interrupt.html), so the
    /// second one's would be saved on its own.
    @Test func closingTheWindowRefusesARunApprovedLater() async throws {
        struct Late: WritePrompter {
            let approval: AsyncStream<Void>
            func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
                for await _ in approval {}
                return .approved(typed: prompt.expectedTypedName)
            }
        }
        try await UnsavedWorkFixture.with { fixture in
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            let session = try #require(fixture.workspace.session)
            #expect(await fixture.workspace.transaction.begin(session: session))
            for try await _ in session.connection.execute("INSERT INTO t (name) VALUES ('first')") {}
            let (approval, approve) = AsyncStream.makeStream(of: Void.self)
            let document = try fixture.newEditor(typing: "DELETE FROM t; INSERT INTO t (name) VALUES ('second')")
            document.run(.all, on: session, presenter: Late(approval: approval))
            // The server ends the transaction before the teardown is done.
            fixture.workspace.beforeClosingConnections = {
                do { for try await _ in session.connection.execute("ROLLBACK") {} } catch { Issue.record(error) }
                approve.finish()
                while await document.isRunning { try? await Task.sleep(for: .milliseconds(5)) }
            }
            fixture.workspace.closeWorkspace()
            await fixture.workspace.closingGraphWork?.value
            #expect(try await fixture.names(in: shop).isEmpty)
        }
    }

    /// Nobody is left to end it, and it holds its locks until the app quits.
    @Test func aTransactionOpenedAfterTheWindowClosedEnds() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            let session = try #require(fixture.workspace.session)
            fixture.workspace.closeWorkspace()
            await fixture.workspace.closingGraphWork?.value
            #expect(await session.connection.ping())
            #expect(await fixture.workspace.transaction.begin(session: session))
            try await until { await !session.connection.ping() }
        }
    }

    /// With Auto-commit off, a run that was started just before opens one.
    @Test func aTransactionOpenedWhileTheWindowClosesEndsToo() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            let session = try #require(fixture.workspace.session)
            let transaction = fixture.workspace.transaction
            fixture.workspace.beforeClosingConnections = {
                #expect(await transaction.begin(session: session))
                let insert = session.connection.execute("INSERT INTO t (name) VALUES ('a')")
                // As soon as the BEGIN is seen, what runs on the connection
                // is stopped and the connection is closed. The INSERT is
                // over before that, or is stopped, or finds it closed.
                do { for try await _ in insert {} } catch DriverError.notConnected {} catch DriverError.cancelled {} catch {
                    Issue.record(error)
                }
            }
            fixture.workspace.closeWorkspace()
            await fixture.workspace.closingGraphWork?.value
            #expect(await !session.connection.ping())
            #expect(try await fixture.names(in: shop).isEmpty)
        }
    }

    /// Without a transaction there is nothing to undo, and what was started
    /// goes on.
    @Test func closingTheWindowLetsAnImportOfItsOwnFinish() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            let session = try #require(fixture.workspace.session)
            let (started, start) = AsyncStream.makeStream(of: Void.self)
            let (released, release) = AsyncStream.makeStream(of: Void.self)
            let running = Task {
                defer { start.finish() }
                _ = try await TransactionScope.run(on: session, options: .init(work: .csvImport)) { scope in
                    start.finish()
                    for await _ in released {}
                    _ = try await scope.run("INSERT INTO t (name) VALUES ('a')")
                    return ((), .commit)
                }
            }
            for await _ in started {}
            fixture.workspace.closeWorkspace()
            await fixture.workspace.closingGraphWork?.value
            release.finish()
            try await running.value
            #expect(try await fixture.names(in: shop) == [.text("a")])
        }
    }

    /// Closing its tab or the window is asked about and ends the import. The
    /// app quits with its last window, so no import can outlive that one.
    @Test(arguments: [true, false])
    func aRunningImportEndsWithItsTabAndWithTheWindow(closesTab: Bool) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            let url = fixture.folder.appendingPathComponent("t.csv")
            try Data("id,name\n1,a\n".utf8).write(to: url)
            workspace.openTool(.importCSV)
            let tab = try #require(workspace.activeTab)
            let model = try #require(workspace.csvImport)
            model.open(url)
            await model.reading?.value
            await model.choose(workspace.objects.first { $0.name == "t" }) { await workspace.columnDetails(of: $0) }
            #expect(!workspace.hasUnsavedChanges(tab))
            // Other work keeps the import waiting for its turn.
            let session = try #require(workspace.session)
            let (started, start) = AsyncStream.makeStream(of: Void.self)
            let (released, release) = AsyncStream.makeStream(of: Void.self)
            let holding = Task {
                defer { start.finish() }
                _ = try await TransactionScope.run(on: session, options: .init(work: .csvImport)) { _ in
                    start.finish()
                    for await _ in released {}
                    return ((), .rollback)
                }
            }
            for await _ in started {}
            workspace.startCSVImport(presenter: nil)
            #expect(workspace.hasUnsavedChanges(tab))
            if closesTab {
                workspace.closeTab(id: tab.id)
                #expect(workspace.csvImport == nil)
                try await until { await !model.isRunning }
            } else {
                #expect(workspace.unsavedWork(before: .closingWindow).items == [.runningImport(of: "t.csv", isUndone: true)])
                workspace.closeWorkspace()
                await workspace.closingGraphWork?.value
            }
            release.finish()
            try await holding.value
            try await until { await !model.isRunning }
            #expect(model.outcome?.kind == .cancelled)
            #expect(try await fixture.names(in: shop).isEmpty)
        }
    }

    /// Its settings and passwords cannot be brought back, so the question
    /// comes for a connection that is not open too, and names its texts.
    @Test func deletingAConnectionAlwaysAsks() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let shop = try await fixture.profile("shop")
            let blog = try await fixture.profile("blog")
            try await fixture.connect(shop)
            _ = try fixture.newEditor(typing: "SELECT 1;")
            try await fixture.connect(blog)
            let asked = listening(to: fixture.workspace)
            fixture.workspace.confirmingDeletion(of: shop)
            fixture.workspace.confirmingDeletion(of: blog)
            #expect(asked.works.map(\.items) == [[.text(of: L("Untitled"))], []])
            #expect(fixture.workspace.profiles.count == 2)
            #expect(fixture.workspace.session != nil)

            asked.answer = .discard
            fixture.workspace.confirmingDeletion(of: shop)
            fixture.workspace.confirmingDeletion(of: blog)
            #expect(fixture.workspace.profiles.isEmpty)
            #expect(fixture.workspace.session == nil)
        }
    }

    private func english() throws -> Bundle {
        try #require(berryModuleBundle.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
    }

    /// The question says what goes and what stays, with what is unsaved or
    /// open in the window, and its default button keeps the connection.
    @Test func theQuestionBeforeDeletingSaysWhatGoesAndWhatStays() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let shop = try await fixture.profile("shop"), store = try #require(fixture.workspace.store)
            try await fixture.connect(shop)
            let document = try fixture.newEditor(typing: "SELECT 1;")
            let session = try #require(fixture.workspace.session)
            #expect(await fixture.workspace.transaction.begin(session: session))
            try store.record(QueryHistoryEntry(profileID: shop.id, sql: "SELECT 1", startedAt: Date(), durationMS: 1, status: "ok"))
            try store.saveSavedQuery(SavedQuery(profileID: shop.id, name: "Orders", sql: "SELECT 2"))
            let asked = listening(to: fixture.workspace)

            fixture.workspace.confirmingDeletion(of: shop)

            let work = try #require(asked.works.first)
            #expect(work.items.contains(.text(of: document.title)) && work.items.contains(.openTransaction))
            let contents = try #require(work.contents)
            #expect(contents.statements > 0 && contents.savedQueries == 1)
            let alert = UnsavedWorkAlert.make(for: work, bundle: try english())
            let lines = alert.informativeText.components(separatedBy: "\n")
            #expect(alert.messageText == "Delete the connection “shop”?")
            #expect(lines.contains("• Settings, saved passwords and MCP access"))
            #expect(lines.contains("• Statements in the history: \(contents.statements)"))
            #expect(!alert.informativeText.contains("Saved plans"), "nothing is said about what there is none of")
            #expect(lines.contains("Saved queries stay, in folders with the name of the connection, and can be used from every connection: 1"))
            #expect(lines.contains("• Open transaction, to be rolled back"))
            #expect(alert.buttons.map(\.title) == ["Delete", "Cancel"])
            #expect(alert.buttons.map(\.keyEquivalent) == ["", "\r"])
        }
    }

    @Test func theQuestionNamesEveryKindWhenNothingCouldBeCounted() throws {
        let work = UnsavedWork(step: .deletingConnection("shop"), items: [], contents: nil)
        let text = UnsavedWorkAlert.make(for: work, bundle: try english()).informativeText
        #expect(text.contains("• Statement history, artifacts, saved plans and diagrams, named points of the schema, names, descriptions and answers about tables and columns, conversations with the assistant"))
        #expect(text.contains("Saved queries stay"))
    }

    /// The text of the open editor is saved while the question is up, and
    /// nothing writes it back afterwards.
    @Test func deletingAnOpenConnectionLeavesNothingOfItButItsSavedQueries() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            let shop = try await fixture.profile("shop"), store = try #require(workspace.store)
            try await fixture.connect(shop)
            let document = try fixture.newEditor(typing: "SELECT 1;")
            #expect(workspace.persistEditor(document))
            try store.saveSavedQuery(SavedQuery(profileID: shop.id, name: "Orders", sql: "SELECT 2"))
            let asked = listening(to: workspace)
            asked.answer = .discard

            workspace.confirmingDeletion(of: shop)

            #expect(workspace.session == nil && workspace.profiles.isEmpty)
            #expect(!workspace.persistEditor(document))
            #expect(try store.editorSessions(profileID: shop.id).isEmpty)
            try await fixture.connect(try await fixture.profile("blog"))
            #expect(workspace.loadSavedQueries().map(\.name) == ["Orders"])
            #expect(workspace.loadSavedQueries().map(\.folder) == ["shop"])
        }
    }

    /// Nothing is deleted by the export, nor when it was stopped: the
    /// question comes again, and only its Delete deletes.
    @Test func deletingAsksAndOffersTheFile() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace, store = try #require(workspace.store), answers = AnnotationAnswers()
            defer { answers.forget() }
            try answers.use(in: workspace)
            let shop = try await fixture.profile("shop"), blog = try await fixture.profile("blog")
            let place = SchemaAnnotation.Place(object: SchemaObjectKey(database: nil, name: "t", kind: "table"))
            let edit = SchemaAnnotations.Edit(place: place, field: .displayName, value: "People", former: nil)
            _ = try SchemaAnnotations(store: store, profileID: shop.id, catalog: nil, engine: .sqlite)
                .confirm([edit], by: "An", seen: [:], at: Date())
            let asked = listening(to: workspace)
            workspace.confirmingDeletion(of: blog)
            let plain = UnsavedWorkAlert.make(for: try #require(asked.works.last), bundle: try english())
            #expect(plain.buttons.map(\.title) == ["Delete", "Cancel"])

            workspace.confirmingDeletion(of: shop)
            let alert = UnsavedWorkAlert.make(for: try #require(asked.works.last), bundle: try english())
            #expect(alert.informativeText.contains("• Names, descriptions and answers about tables and columns: 1"))
            #expect(alert.buttons.map(\.title) == ["Delete", "Export Names…", "Cancel"])
            #expect(alert.buttons.map(\.keyEquivalent) == ["", "", "\r"])

            // The panel is closed without a place.
            asked.answer = .export
            var panels = 0
            answers.onChoosingPlace = { panels += 1 }
            let before = asked.works.count
            workspace.confirmingDeletion(of: shop)
            try await waitUntil { panels == 1 }
            for _ in 0..<20 { await Task.yield() }
            #expect(asked.works.count == before + 1 && workspace.profiles.contains { $0.id == shop.id })

            let file = fixture.folder.appendingPathComponent("names.json")
            answers.place = file
            answers.onChoosingPlace = { asked.answer = .discard }
            workspace.confirmingDeletion(of: shop)
            try await waitUntil { !workspace.profiles.contains { $0.id == shop.id } }
            #expect(try AnnotationFile.contents(from: Data(contentsOf: file)).annotations.map(\.value) == ["People"])
            #expect(try store.annotatedCatalogs(profileID: shop.id).isEmpty)
        }
    }

    /// Of the two databases, one has nothing that this version shows.
    @Test func whatIsNotShownIsAskedForBeforeAConnectionGoes() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace, store = try #require(workspace.store), answers = AnnotationAnswers()
            defer { answers.forget() }
            try answers.use(in: workspace)
            let shop = try await fixture.profile("shop")
            let place = SchemaAnnotation.Place(object: SchemaObjectKey(database: nil, name: "t", kind: "table"))
            func add(_ value: String, _ field: SchemaAnnotation.Field, in catalog: String?) throws {
                let edit = SchemaAnnotations.Edit(place: place, field: field, value: value, former: nil)
                let names = SchemaAnnotations(store: store, profileID: shop.id, catalog: catalog, engine: .sqlite)
                #expect(try names.confirm([edit], by: nil, seen: [:], at: Date()).isEmpty)
            }
            let later = SchemaAnnotation.Field(rawValue: "colour")
            try add("People", .displayName, in: "one")
            try add("Blue", later, in: "one")
            try add("Green", later, in: "two")
            let file = fixture.folder.appendingPathComponent("names.json")
            answers.place = file
            var panels = 0
            answers.onChoosingPlace = { panels += 1 }

            #expect(await workspace.exportAllAnnotations(of: shop))
            // Each question and each result says which database it is about.
            let asked = ["one", "two"].map { AnnotationExport(notShown: 1, isBeforeDeletion: true, database: $0) }
            #expect(answers.exports == asked && panels == 1)
            let left = "\n\n" + AnnotationScreenText.notShown(1)
            #expect(answers.told == [
                L("The names were exported") + ": " + AnnotationScreenText.database("one") + left,
                L("Nothing was exported") + ": " + AnnotationScreenText.database("two") + left,
            ])
            #expect(try AnnotationFile.contents(from: Data(contentsOf: file)).annotations.map(\.value) == ["People"])

            answers.withNotShown = true
            #expect(await workspace.exportAllAnnotations(of: shop))
            #expect(panels == 3 && answers.told.count == 2)
            #expect(try AnnotationFile.contents(from: Data(contentsOf: file)).annotations.map(\.value) == ["Green"])

            // With one database there is nothing to tell apart.
            let blog = try await fixture.profile("blog")
            let names = SchemaAnnotations(store: store, profileID: blog.id, catalog: "one", engine: .sqlite)
            let edit = SchemaAnnotations.Edit(place: place, field: later, value: "Red", former: nil)
            #expect(try names.confirm([edit], by: nil, seen: [:], at: Date()).isEmpty)
            #expect(await workspace.exportAllAnnotations(of: blog))
            #expect(answers.exports.last == AnnotationExport(notShown: 1, isBeforeDeletion: true))
        }
    }

    @Test func theSettingsKeptUnderAConnectionGo() throws {
        let name = "berry-tests-\(UUID().uuidString)", shop = UUID(), blog = UUID()
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let keys = [shop, blog].map { id in
            [AIPanelController.consentVersionKey(id), ProductionAutoRun.choiceKey(id), "berry.backup.folders.\(id.uuidString)"]
        }
        for key in keys.joined() { defaults.set(1, forKey: key) }
        WorkspaceViewModel.forgetSettings(of: shop, in: defaults)
        #expect(keys[0].allSatisfy { defaults.object(forKey: $0) == nil })
        #expect(keys[1].allSatisfy { defaults.object(forKey: $0) != nil })
    }

    /// Text in a cell that was not left yet is staged nowhere.
    @Test func quittingNamesTheTextOfACell() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let table = NSTableView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let cell = EditableCellField(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        cell.isEditable = true
        cell.stringValue = "a"
        cell.shownText = "a"
        table.addSubview(cell)
        window.contentView = table
        defer { window.contentView = nil }
        #expect(window.makeFirstResponder(cell))
        let asked = Asked()
        #expect(WorkspaceViewModel.mayQuit([], windows: [window], ask: asked.ask))
        let editor = try #require(cell.currentEditor() as? NSTextView)
        editor.insertText("b", replacementRange: editor.selectedRange())
        #expect(!WorkspaceViewModel.mayQuit([], windows: [window], ask: asked.ask))
        #expect(asked.works.map(\.items) == [[.cellText]])
        #expect(cell.currentEditor() === editor, "Cancel leaves the cell in editing")
    }

    /// Refuses the text of the cell it belongs to on the turn after the
    /// editing ends, as the grid does with a text its column does not take.
    private final class RefusingGrid: NSObject, NSTextFieldDelegate {
        let state: TableTabState
        init(_ state: TableTabState) { self.state = state }

        func controlTextDidEndEditing(_ notification: Notification) {
            DispatchQueue.main.async { self.state.staging.editError = "refused" }
        }
    }

    /// Such a text is staged nowhere, so the step stops once and the grid
    /// says why. The next attempt goes on.
    @Test func aRefusedCellTextStopsTheStepOnce() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            workspace.select(try #require(workspace.objects.first { $0.name == "t" }))
            guard case .table(let state) = workspace.activeTab else {
                throw DriverError.unsupported("no table tab opened")
            }
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            let cell = EditableCellField(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
            let grid = RefusingGrid(state)
            cell.isEditable = true
            cell.delegate = grid
            window.contentView?.addSubview(cell)
            #expect(window.makeFirstResponder(cell))
            let editor = try #require(cell.currentEditor() as? NSTextView)
            editor.insertText("1e999", replacementRange: editor.selectedRange())

            var ran = 0
            workspace.confirmingUnsavedWork(before: .disconnecting, window: window) { ran += 1 }
            // After everything the call left for later turns.
            await withCheckedContinuation { done in
                DispatchQueue.main.async { DispatchQueue.main.async { done.resume() } }
            }
            #expect(ran == 0)
            #expect(state.editError == "refused")
            workspace.confirmingUnsavedWork(before: .disconnecting, window: window) { ran += 1 }
            #expect(ran == 1)
            withExtendedLifetime(grid) {}
        }
    }

    @Test func savingWritesTheFileAndGoesOn() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let file = fixture.folder.appendingPathComponent("report.sql")
            try "SELECT 1;".write(to: file, atomically: true, encoding: .utf8)
            let document = try #require(try await fixture.workspace.openSQLFile(at: file))
            document.text = "SELECT 2;"
            let asked = listening(to: fixture.workspace)
            asked.answer = .save
            var closed = 0
            fixture.workspace.confirmingUnsavedWork(before: .closingTabs) { closed += 1 }
            #expect(closed == 1)
            #expect(try String(contentsOf: file, encoding: .utf8) == "SELECT 2;")

            // A file that cannot be written keeps the tab, and says why.
            document.text = "SELECT 3;"
            document.fileURL = fixture.folder.appendingPathComponent("gone/report.sql")
            fixture.workspace.confirmingUnsavedWork(before: .closingTabs) { closed += 1 }
            #expect(closed == 1)
            #expect(fixture.workspace.fileOpenError != nil)
        }
    }

    @Test func quittingAsksOnceForEveryWindow() async throws {
        try await UnsavedWorkFixture.with { first in
            try await UnsavedWorkFixture.with { second in
                first.workspace.newMongoShellTab(title: "one")
                second.workspace.newMongoShellTab(title: "two")
                for tab in first.workspace.tabs + second.workspace.tabs {
                    if case .mongoShell(let state) = tab { state.text = "db.users.find({})" }
                }
                let asked = Asked()
                let both = [first.workspace, second.workspace]
                #expect(!WorkspaceViewModel.mayQuit(both, ask: asked.ask))
                #expect(asked.works.map(\.items) == [[.text(of: "one"), .text(of: "two")]])
                asked.answer = .discard
                #expect(WorkspaceViewModel.mayQuit(both, ask: asked.ask))
                first.workspace.closeAllTabs()
                second.workspace.closeAllTabs()
                #expect(WorkspaceViewModel.mayQuit(both, ask: asked.ask))
                #expect(asked.works.count == 2)
            }
        }
    }

    /// The text on the page of a table can be saved from the question, and the
    /// tab closes once it is.
    @Test(arguments: [UnsavedWork.Answer.save, .discard, .cancel])
    func closingAPageAsksAboutItsText(answer: UnsavedWork.Answer) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace, answers = AnnotationAnswers()
            defer { answers.forget() }
            try answers.use(in: workspace)
            try await fixture.connect(try await fixture.profile("shop"))
            let (tab, names) = try await typeOnAPage(in: workspace)
            let label = AnnotationScreenText.label(.description, of: "t.name")
            #expect(workspace.unsavedWork(before: .quitting).items == [.annotation(label)])
            #expect(workspace.unsavedWork(before: .quitting).save == nil)

            let asked = listening(to: workspace)
            asked.answer = answer
            let isTaken = await goesOn(workspace, before: .closingTabs, in: [tab])
            #expect(isTaken == (answer != .cancel))
            #expect(asked.works.map(\.items) == [[.annotation(label)]] && asked.works.first?.save != nil)
            let kept = try await workspace.annotations()?.all()
            #expect(kept?.map(\.value) == (answer == .save ? ["As they sign"] : []))
            #expect(names.hasUnsavedText == (answer == .cancel))
        }
    }

    /// Neither by a save that has begun nor by a field that saves as it goes.
    @Test(arguments: [UnsavedWork.Step.closingTabs, .closingWindow, .disconnecting, .quitting], [false, true])
    func aDiscardedTextIsNeverStored(step: UnsavedWork.Step, isBeingSaved: Bool) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace, answers = AnnotationAnswers()
            defer { answers.forget() }
            try answers.use(in: workspace)
            try await fixture.connect(try await fixture.profile("shop"))
            let (tab, names) = try await typeOnAPage(in: workspace)
            let stored = try #require(try await workspace.annotations())
            let asked = listening(to: workspace)
            asked.answer = .discard
            if isBeingSaved { names.save() }
            if step == .quitting {
                #expect(WorkspaceViewModel.mayQuit([workspace], ask: asked.ask))
            } else {
                let isTaken = await goesOn(workspace, before: step, in: step == .closingTabs ? [tab] : nil) {
                    switch step {
                    case .closingTabs: workspace.closeTab(id: tab.id)
                    case .closingWindow: workspace.closeWorkspace()
                    default: workspace.disconnect()
                    }
                }
                #expect(isTaken)
            }
            #expect(asked.works.count == 1)
            await names.saving?.value
            names.save()
            await names.saving?.value
            #expect(try stored.all().isEmpty)
        }
    }

    /// A description on the page of `t` that is not saved.
    private func typeOnAPage(in workspace: WorkspaceViewModel) async throws -> (tab: WorkspaceTab, names: AnnotationEditor) {
        workspace.showObject(try #require(workspace.objects.first { $0.name == "t" }), at: .overview)
        let tab = try #require(workspace.activeTab)
        guard case .object(let state) = tab else { throw DriverError.unsupported("no page opened") }
        await state.waitUntilRead()
        let names = try #require(state.names)
        await names.load()
        #expect(!workspace.hasUnsavedChanges(tab))
        names.edit(.init(column: "name", field: .description))
        names.draft?.text = "As they sign"
        return (tab: tab, names: names)
    }

    /// Whether `step` is taken, once everything it waits for has ended.
    private func goesOn(
        _ workspace: WorkspaceViewModel, before step: UnsavedWork.Step, in tabs: [WorkspaceTab]? = nil, then action: @escaping @MainActor () -> Void = {}
    ) async -> Bool {
        await withCheckedContinuation { (result: CheckedContinuation<Bool, Never>) in
            workspace.confirmingUnsavedWork(
                in: tabs, before: step,
                then: {
                    action()
                    result.resume(returning: true)
                },
                otherwise: { result.resume(returning: false) }
            )
        }
    }

    /// A registered screen that holds typed texts. Its tab is open.
    @MainActor
    private final class TypingScreen {
        let id = UUID().uuidString
        var texts: [String]
        var canSave = true
        /// The Close of the screen itself.
        private(set) var close: () -> Void = {}
        /// Whether the connection was still there at the end of each save.
        private(set) var hadSession: [Bool] = []

        init(_ texts: [String], in workspace: WorkspaceViewModel) {
            self.texts = texts
            WorkspaceScreens.register(WorkspaceScreen(
                id: id, title: "Typing", systemImage: "star", menu: .database, isEnabled: { _ in false }, onOpen: { _ in }, facts: { _ in [] },
                content: { [self] _, _, close in
                    self.close = close
                    return AnyView(EmptyView())
                },
                unsaved: { [self] in unsaved(in: $0) }
            ))
            workspace.openScreen(id)
        }

        private func unsaved(in workspace: WorkspaceViewModel) -> WorkspaceScreen.UnsavedText? {
            guard !texts.isEmpty else { return nil }
            return WorkspaceScreen.UnsavedText(
                labels: texts,
                save: { [self] in
                    for _ in 0..<5 { await Task.yield() }
                    hadSession.append(workspace.session != nil)
                    if canSave { texts = [] }
                    return canSave
                },
                discard: { [self] in texts = [] }
            )
        }
    }

    /// The step waits until all texts of the screen are saved, and does not
    /// come when one is not.
    @Test(arguments: [UnsavedWork.Step.closingTabs, .closingWindow, .disconnecting])
    func aScreenSavesItsTextsFirst(step: UnsavedWork.Step) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            let screen = TypingScreen(["Name of “t”", "Name of “t.id”"], in: workspace)
            let tabs = step == .closingTabs ? [try #require(workspace.activeTab)] : nil
            let end: @MainActor () -> Void = {
                if step == .disconnecting { workspace.disconnect() } else { workspace.closeTab(id: "tool:\(screen.id)") }
            }
            let asked = listening(to: workspace)
            #expect(await !goesOn(workspace, before: step, in: tabs, then: end))
            #expect(screen.texts.count == 2 && screen.hadSession.isEmpty)

            asked.answer = .save
            screen.canSave = false
            #expect(await !goesOn(workspace, before: step, in: tabs, then: end))
            #expect(screen.texts.count == 2 && workspace.session != nil && workspace.tab(for: "tool:\(screen.id)") != nil)

            screen.canSave = true
            #expect(await goesOn(workspace, before: step, in: tabs, then: end))
            #expect(screen.texts.isEmpty && screen.hadSession == [true, true])
            #expect(asked.works.count == 3 && asked.works.allSatisfy {
                $0.items == [.annotation("Name of “t”"), .annotation("Name of “t.id”")] && $0.save != nil
            })
            #expect((workspace.session == nil) == (step == .disconnecting))
        }
    }

    /// Begins `step` with an open connection and one unsaved text, and answers
    /// its question with Save. `body` runs before the text is saved, and gets
    /// what became of the step so far.
    private func whileSaving(
        onAPage: Bool, before step: UnsavedWork.Step,
        _ body: @MainActor (WorkspaceViewModel, Asked, WaitingStep, () -> [Bool]) async throws -> Void
    ) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace, answers = AnnotationAnswers()
            defer { answers.forget() }
            try answers.use(in: workspace)
            try await fixture.connect(try await fixture.profile("shop"))
            if onAPage { _ = try await typeOnAPage(in: workspace) } else { _ = TypingScreen(["one"], in: workspace) }
            let asked = listening(to: workspace)
            asked.answer = .save
            var steps: [Bool] = []
            workspace.confirmingUnsavedWork(before: step, then: { steps.append(true) }, otherwise: { steps.append(false) })
            #expect(steps.isEmpty)
            let waiting = try #require(workspace.waitingStep)
            try await body(workspace, asked, waiting) { steps }
        }
    }

    /// Until everything that waits for the save has run.
    private func end(_ waiting: WaitingStep) async {
        _ = await waiting.saving.value
        for _ in 0..<20 { await Task.yield() }
    }

    /// The person went on, so the first step must not end what is there now.
    @Test(arguments: [true, false])
    func aLateSaveTakesNoStepAfterAnotherQuestion(onAPage: Bool) async throws {
        try await whileSaving(onAPage: onAPage, before: .disconnecting) { workspace, asked, waiting, steps in
            asked.answer = .discard
            var isTaken = false
            workspace.confirmingUnsavedWork(before: .disconnecting) { isTaken = true }
            #expect(isTaken && steps() == [false] && workspace.waitingStep == nil)
            await end(waiting)
            #expect(steps() == [false] && workspace.unsavedWork(before: .disconnecting).items.isEmpty)
        }
    }

    @Test(arguments: [true, false])
    func aLateSaveTakesNoStepOnAnotherConnection(onAPage: Bool) async throws {
        try await whileSaving(onAPage: onAPage, before: .disconnecting) { workspace, _, waiting, steps in
            workspace.disconnect()
            #expect(workspace.unsavedWork(before: .disconnecting).items.isEmpty)
            await end(waiting)
            #expect(steps() == [false] && workspace.waitingStep == nil)
        }
    }

    @Test func aStepThatWaitsCanBeGivenUp() async throws {
        try await whileSaving(onAPage: false, before: .closingWindow) { workspace, _, waiting, steps in
            workspace.stopWaitingForSave()
            #expect(steps() == [false] && workspace.waitingStep == nil)
            await end(waiting)
            #expect(steps() == [false] && workspace.unsavedWork(before: .closingWindow).items.isEmpty)
        }
    }

    /// A tab that came while a text was saved was in no question.
    @Test(arguments: [true, false])
    func closingAllTabsLeavesThoseOpenedMeanwhile(onAPage: Bool) async throws {
        try await whileSaving(onAPage: onAPage, before: .closingWindow) { workspace, _, _, _ in
            workspace.confirmingClose(of: workspace.tabs)
            let waiting = try #require(workspace.waitingStep)
            workspace.newMongoShellTab(title: "later")
            guard case .mongoShell(let later)? = workspace.activeTab else { throw DriverError.unsupported("no shell opened") }
            later.text = "db.users.find({})"
            await end(waiting)
            #expect(workspace.tabs.map(\.title) == ["later"])
        }
    }

    /// The reason stands in the tab, which another one can hide.
    @Test func aFailedSaveBringsItsTabForward() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace, screen = TypingScreen(["one"], in: workspace)
            screen.canSave = false
            workspace.newMongoShellTab(title: "in front")
            #expect(workspace.activeTab?.title == "in front")
            listening(to: workspace).answer = .save
            #expect(await !goesOn(workspace, before: .closingWindow))
            #expect(workspace.activeTabID == "tool:\(screen.id)")
        }
    }

    @Test(arguments: [true, false])
    func theCloseOfAScreenAsks(inItsOwnWindow: Bool) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace, screen = TypingScreen(["one"], in: workspace)
            let service = try #require(URL(string: "https://example.invalid"))
            let license = LicenseManager(client: LicenseClient(baseURL: service))
            if inItsOwnWindow { workspace.detachTab("tool:\(screen.id)") }
            _ = try #require(WorkspaceScreens.screen(screen.id)).view(in: workspace, license)
            let asked = listening(to: workspace)
            screen.close()
            #expect(asked.works.map(\.items) == [[.annotation("one")]] && workspace.tab(for: "tool:\(screen.id)") != nil)
            asked.answer = .discard
            screen.close()
            #expect(workspace.tab(for: "tool:\(screen.id)") == nil && workspace.detachedTabIDs.isEmpty)
        }
    }

    /// The app has to know at once, so nothing that is saved later is
    /// offered.
    @Test func quittingNamesTheTextsOfAScreen() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let screen = TypingScreen(["Name of “t”"], in: fixture.workspace), asked = Asked()
            #expect(!WorkspaceViewModel.mayQuit([fixture.workspace], ask: asked.ask))
            #expect(asked.works.map(\.items) == [[.annotation("Name of “t”")]] && asked.works.first?.save == nil)
            asked.answer = .discard
            #expect(WorkspaceViewModel.mayQuit([fixture.workspace], ask: asked.ask))
            #expect(screen.texts.isEmpty)
            #expect(WorkspaceViewModel.mayQuit([fixture.workspace], ask: asked.ask) && asked.works.count == 2)
        }
    }

    /// Its view can save as it goes, so the texts are forgotten before.
    @Test(arguments: [UnsavedWork.Step.closingTabs, .closingWindow, .disconnecting])
    func screensForgetTheirTextsBeforeTheStep(step: UnsavedWork.Step) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            let first = TypingScreen(["one"], in: workspace), second = TypingScreen(["two"], in: workspace)
            listening(to: workspace).answer = .discard
            var left = ["not asked"]
            let isTaken = await goesOn(workspace, before: step, in: step == .closingTabs ? workspace.tabs : nil) {
                left = first.texts + second.texts
            }
            #expect(isTaken && left.isEmpty)
        }
    }

    /// Only what closes is asked about, and saving is offered for one tab.
    @Test func twoScreensAreOneQuestion() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            let first = TypingScreen(["one"], in: workspace), second = TypingScreen(["two"], in: workspace)
            let asked = listening(to: workspace)
            #expect(await !goesOn(workspace, before: .closingWindow))
            #expect(asked.works.last?.items == [.annotation("one"), .annotation("two")] && asked.works.last?.save == nil)

            asked.answer = .save
            let tab = try #require(workspace.tab(for: "tool:\(first.id)"))
            #expect(await goesOn(workspace, before: .closingTabs, in: [tab]))
            #expect(asked.works.last?.items == [.annotation("one")] && first.texts.isEmpty && second.texts == ["two"])
            #expect(await goesOn(workspace, before: .closingWindow))
            #expect(asked.works.last?.items == [.annotation("two")] && second.texts.isEmpty)
        }
    }

    /// The page of an object can open a screen while the main window is
    /// closed. The last tab in a window of its own takes it along, and no other
    /// tab does.
    @Test(arguments: [UnsavedWork.Step.closingTabs, .quitting], [UnsavedWork.Answer.save, .discard, .cancel])
    func theLastWindowAsksAboutTheScreensOfTheMainOne(step: UnsavedWork.Step, answer: UnsavedWork.Answer) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            _ = try fixture.newEditor(typing: "")
            let last = try #require(workspace.activeTab)
            _ = try fixture.newEditor(typing: "")
            let other = try #require(workspace.activeTab)
            for tab in [last, other] { workspace.detachTab(tab.id) }
            _ = TypingScreen(["before"], in: workspace)
            #expect(workspace.unsavedWork(in: [last], before: .closingTabs).items.isEmpty)
            workspace.closeWorkspace()
            await workspace.closingGraphWork?.value

            // The question of the main window was about that one.
            #expect(workspace.unsavedWork(before: .quitting).items.isEmpty)
            let screen = TypingScreen(["after"], in: workspace)
            let asked = listening(to: workspace)
            asked.answer = answer
            #expect(await goesOn(workspace, before: .closingTabs, in: [other]) { workspace.closeDetachedTab(other.id) })
            #expect(asked.works.isEmpty && screen.texts == ["after"])

            if step == .quitting {
                // Saving a screen takes longer than quitting can wait.
                #expect(WorkspaceViewModel.mayQuit([workspace], ask: asked.ask) == (answer == .discard))
            } else {
                let isTaken = await goesOn(workspace, before: step, in: [last]) { workspace.closeDetachedTab(last.id) }
                #expect(isTaken == (answer != .cancel))
                #expect((workspace.tab(for: "tool:\(screen.id)") == nil) == isTaken)
                #expect(screen.hadSession == (answer == .save ? [true] : []))
            }
            #expect(asked.works.map(\.items) == [[.annotation("after")]])
            #expect((asked.works.first?.save != nil) == (step == .closingTabs))
            #expect(screen.texts.isEmpty == (answer == .discard || step == .closingTabs && answer == .save))
            if workspace.detachedTabIDs.contains(last.id) { workspace.closeDetachedTab(last.id) }
            await workspace.closingGraphWork?.value
        }
    }

    /// The screen brings the window back. What the window held before was
    /// named when it closed first.
    @Test func aMainWindowShownAgainAsksOnlyAboutItsScreens() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            _ = try fixture.newEditor(typing: "")
            let last = try #require(workspace.activeTabID)
            workspace.detachTab(last)
            workspace.newMongoShellTab(title: "shell")
            guard case .mongoShell(let shell)? = workspace.activeTab else { throw DriverError.unsupported("no shell opened") }
            shell.text = "db.t.find({});"
            #expect(workspace.unsavedWork(before: .closingWindow).items == [.text(of: "shell")])
            workspace.closeWorkspace()
            await workspace.closingGraphWork?.value
            #expect(workspace.unsavedWork(before: .closingWindow).items.isEmpty)

            let screen = TypingScreen(["after"], in: workspace), asked = listening(to: workspace)
            asked.answer = .discard
            #expect(await goesOn(workspace, before: .closingWindow) { workspace.closeWorkspace() })
            #expect(asked.works.map(\.items) == [[.annotation("after")]])
            #expect(workspace.tab(for: "tool:\(screen.id)") == nil && workspace.detachedTabIDs == [last])
            workspace.closeDetachedTab(last)
            await workspace.closingGraphWork?.value
        }
    }

    /// A person goes on working in its panes.
    @Test func rowsStagedInAMainWindowShownAgainAreNamed() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            workspace.select(try #require(workspace.objects.first { $0.name == "t" }))
            guard case .table(let state)? = workspace.activeTab else { throw DriverError.unsupported("no table tab opened") }
            try await until { await state.canInsert }
            state.discard()
            _ = try fixture.newEditor(typing: "")
            let other = try #require(workspace.activeTab)
            workspace.detachTab(other.id)
            let window = await fixture.mainWindowShownAgain()
            defer { window.close() }
            #expect(workspace.unsavedWork(before: .quitting).items.isEmpty)

            state.pasteRows("2\tb")
            let rows = [UnsavedWork.Item.rowChanges(count: 1, in: "t")]
            for step in [UnsavedWork.Step.quitting, .closingWindow] { #expect(workspace.unsavedWork(before: step).items == rows, "\(step)") }
            // The main window stays then.
            #expect(workspace.unsavedWork(in: [other], before: .closingTabs).items.isEmpty)
            // Asked once, as when it closed first.
            workspace.closeWorkspace()
            #expect(workspace.unsavedWork(before: .quitting).items.isEmpty)
            workspace.closeDetachedTab(other.id)
            await workspace.closingGraphWork?.value
        }
    }

    /// As what is typed for a new table, which has no place to be saved.
    @Test func theLastWindowAsksAboutANewTableOnce() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            _ = try fixture.newEditor(typing: "")
            let last = try #require(workspace.activeTab)
            workspace.detachTab(last.id)
            workspace.closeWorkspace()
            await workspace.closingGraphWork?.value

            workspace.open(from: last.id) { workspace.openTool(.newTable) }
            let draft = try #require(workspace.newTableDraft)
            draft.design.name = "customers"
            let asked = listening(to: workspace)
            #expect(await !goesOn(workspace, before: .closingTabs, in: [last]))
            #expect(await !goesOn(workspace, before: .closingTabs, in: workspace.tabs))
            #expect(asked.works.map(\.items) == [[.newTable], [.newTable]])
            #expect(workspace.newTableDraft === draft)
            workspace.closeDetachedTab(last.id)
            #expect(workspace.newTableDraft == nil)
            await workspace.closingGraphWork?.value
        }
    }

    /// Quitting keeps an editor's text in the store. A reset deletes the
    /// store, and with it a text saved there as a query.
    @Test func aResetNamesTheTextsThatQuittingKeeps() async throws {
        try await UnsavedWorkFixture.with { fixture in
            try await fixture.connect(try await fixture.profile("shop"))
            let document = try fixture.newEditor(typing: "SELECT 1;")
            let asked = Asked()
            #expect(WorkspaceViewModel.mayQuit([fixture.workspace], ask: asked.ask))
            #expect(!WorkspaceViewModel.mayQuit([fixture.workspace], step: .resetting, ask: asked.ask))
            #expect(asked.works.map(\.items) == [[.text(of: document.title)]])
            #expect(asked.works.first?.save == nil)
        }
    }

    /// A file outlives the reset, a query saved in the store does not. The
    /// button says what it does: it deletes more than the listed texts.
    @Test func aResetOffersToSaveIntoAFileOnly() async throws {
        try await UnsavedWorkFixture.with { fixture in
            try await fixture.connect(try await fixture.profile("shop"))
            let document = try fixture.newEditor(typing: "SELECT 1;")
            document.fileURL = fixture.folder.appendingPathComponent("one.sql")
            let work = fixture.workspace.unsavedWork(before: .resetting)
            #expect(work.items == [.text(of: document.title)])
            #expect(work.save != nil)
            let english = try #require(berryModuleBundle.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
            #expect(UnsavedWorkAlert.make(for: work, bundle: english).buttons.map(\.title).contains("Reset & Quit"))
        }
    }

    /// Return and Escape both have to be safe, in a language where AppKit
    /// does not know the Cancel button by its title too.
    @Test(arguments: ["en", "vi"])
    func theSafeButtonAnswersReturnAndEscape(language: String) throws {
        let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        let cancel = bundle.localizedString(forKey: "Cancel", value: nil, table: nil)
        let discard = bundle.localizedString(forKey: "Discard Changes", value: nil, table: nil)

        let plain = UnsavedWorkAlert.make(for: UnsavedWork(step: .disconnecting, items: Self.expected), bundle: bundle)
        #expect(plain.buttons.map(\.title) == [discard, cancel])
        #expect(plain.buttons.map(\.keyEquivalent) == ["", "\r"])
        #expect(plain.buttons[0].hasDestructiveAction)
        let escape = try #require(plain.window.contentView?.subviews.compactMap { $0 as? NSButton }.first {
            $0.keyEquivalent == "\u{1b}"
        })
        #expect(escape.target === plain.buttons[1])

        let saving = UnsavedWorkAlert.make(
            for: UnsavedWork(step: .closingTabs, items: [.text(of: "report.sql")], save: { nil }), bundle: bundle
        )
        let save = bundle.localizedString(forKey: "Save", value: nil, table: nil)
        #expect(saving.buttons.map(\.title) == [save, discard, cancel])
        #expect(saving.buttons.map(\.keyEquivalent) == ["\r", "d", "\u{1b}"])
        #expect(saving.buttons[1].keyEquivalentModifierMask == .command)
    }

    @Test func aLongListIsCut() {
        func lines(_ count: Int) -> Int {
            let items = (1...count).map { UnsavedWork.Item.text(of: "query \($0)") }
            return UnsavedWorkAlert.make(for: UnsavedWork(step: .quitting, items: items))
                .informativeText.components(separatedBy: "\n").count
        }
        #expect(lines(6) == 7)
        #expect(lines(7) == 7)
        #expect(lines(40) == 7)
    }

    /// Resolved against vi.lproj, since in English a missing entry reads the
    /// same as a present one.
    @Test func everySentenceIsTranslated() throws {
        let bundles = try ["en", "vi"].map { language in
            let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
            return try #require(Bundle(path: path))
        }
        let steps: [UnsavedWork.Step] = [
            .closingTabs, .closingWindow, .disconnecting, .connecting, .reconnecting, .rereading, .replacingResults,
            .deletingConnection("x"), .resettingSample("x"), .quitting, .resetting,
        ]
        for step in steps {
            let titles = bundles.map { UnsavedWorkAlert.make(for: UnsavedWork(step: step, items: [.newTable]), bundle: $0).messageText }
            #expect(titles[0] != titles[1])
        }
        var contents = ConnectionContents()
        (contents.statements, contents.results, contents.plans, contents.diagrams) = (1, 2, 3, 4)
        (contents.conversations, contents.savedQueries, contents.schemaPoints, contents.annotations) = (5, 6, 7, 8)
        for contents in [contents, ConnectionContents(), nil] {
            let work = UnsavedWork(step: .deletingConnection("x"), items: [], contents: contents)
            let lines = bundles.map { UnsavedWorkAlert.make(for: work, bundle: $0).informativeText.split(separator: "\n") }
            #expect(lines[0].count == lines[1].count)
            for (english, vietnamese) in zip(lines[0], lines[1]) { #expect(english != vietnamese) }
        }
        for step in [UnsavedWork.Step.closingTabs, .closingWindow, .disconnecting, .connecting, .rereading, .replacingResults, .quitting] {
            let work = UnsavedWork(step: step, items: [.runningBackup(of: "x")])
            let alerts = bundles.map { UnsavedWorkAlert.make(for: work, bundle: $0) }
            #expect(alerts[0].messageText != alerts[1].messageText)
            #expect(alerts[0].buttons[0].title != alerts[1].buttons[0].title)
        }
        let items: [UnsavedWork.Item] = [
            .rowChanges(count: 3, in: "x"), .text(of: "x"), .tableDesign(of: "x"), .newTable, .plannedChanges(count: 2, in: "x"), .document(in: "x"),
            .cellText, .openTransaction, .transactionAtRisk, .runningBackup(of: "x"), .runningClient("psql", file: "x"), .runningScript(in: "x"),
            .runningReplace(of: "x"), .runningWork("x"),
            .runningReading(of: "x", keepsNumbers: true), .runningReading(of: "x", keepsNumbers: false),
        ] + [true, false].flatMap { isUndone -> [UnsavedWork.Item] in
            [.runningRestore(of: "x", isUndone: isUndone), .runningImport(of: "x", isUndone: isUndone)]
        }
        let texts = bundles.map { bundle in
            // One at a time: a longer list is cut.
            items.flatMap {
                UnsavedWorkAlert.make(for: UnsavedWork(step: .quitting, items: [$0], mayFinishOnServer: true), bundle: bundle)
                    .informativeText.split(separator: "\n")
            }
        }
        #expect(texts[0].count == items.count * 3)
        for (english, vietnamese) in zip(texts[0], texts[1]) { #expect(english != vietnamese) }
    }
}

/// The sheet in which a document is typed.
@MainActor
@Suite("Unsaved document", .oneKeyboard)
struct UnsavedDocumentTests {
    /// An attempt that the connection was lost on may have reached the
    /// server, so the next one has to be the same document.
    @Test func everyAttemptInsertsTheSameDocument() async throws {
        let state = CollectionTabState(
            ref: CollectionRef(database: "shop", name: "users"), kind: .document, connection: GateTestDataSourceConnection()
        )
        var sent: [BerryDocument] = []
        func attempt(_ refusal: String) async throws -> String? {
            let result = try await state.save(.object([("name", .string("An"))]), opened: nil) { changes in
                for case .insert(_, let document) in changes { sent.append(document) }
                return DataSourceBatchOutcome(succeeded: 0, outcome: .failed(refusal))
            }
            if case .refused(let reason)? = result { return reason }
            return nil
        }
        #expect(try await attempt("connection lost") == "connection lost")
        #expect(try await attempt("connection lost") == "connection lost")
        let id = try #require(sent[0]["_id"])
        #expect(sent[1] == sent[0])
        guard case .objectID(let hex) = id else {
            Issue.record("not an ObjectId: \(id)")
            return
        }
        #expect(hex.count == 24)
        #expect(try await attempt("E11000 duplicate key error dup key: { _id: ObjectId('\(hex)') }")?.contains("E11000") == false)
        #expect(try await attempt("E11000 duplicate key error dup key: { email: \"a\" }")?.contains("E11000") == true)

        // The next document typed is another one.
        state.documentSheetClosed()
        _ = try await attempt("connection lost")
        #expect(sent.last?["_id"] != id)
    }

    @Test func aTypedIDIsKept() async throws {
        let state = CollectionTabState(
            ref: CollectionRef(database: "shop", name: "users"), kind: .document, connection: GateTestDataSourceConnection()
        )
        var sent: [BerryDocument] = []
        _ = try await state.save(.object([("_id", .int(7))]), opened: nil) { changes in
            for case .insert(_, let document) in changes { sent.append(document) }
            return DataSourceBatchOutcome(succeeded: 1, outcome: .succeeded)
        }
        #expect(sent == [.object([("_id", .int(7))])])
    }

    @Test func closingTheSheetAsksOnceTheTextWasEdited() async throws {
        let state = CollectionTabState(
            ref: CollectionRef(database: "shop", name: "users"), kind: .document, connection: GateTestDataSourceConnection()
        )
        var asked: [[UnsavedWork.Item]] = []
        let editor = DocumentEditor(.object([]), isNew: true, canWrite: true, collection: state)
        let sheet = DocumentCellViewerSheet(
            editor: editor, session: nil, canWrite: true,
            ask: { work, _, answer in
                asked.append(work.items)
                answer(.cancel)
            },
            write: { _, _ in DataSourceBatchOutcome(succeeded: 1, affected: 1, outcome: .succeeded) }
        )
        let host = NSHostingView(rootView: sheet)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 520), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        func textView(_ view: NSView) -> NSTextView? {
            view as? NSTextView ?? view.subviews.lazy.compactMap(textView).first
        }
        host.layoutSubtreeIfNeeded()
        let typing = try #require(textView(host))

        press("\u{1b}", keyCode: 53, in: window)
        #expect(asked.isEmpty)

        window.makeFirstResponder(typing)
        typing.selectAll(nil)
        typing.insertText(#"{"name": "An"}"#, replacementRange: typing.selectedRange())
        for _ in 0..<7_500 where !state.isEditingDocument { try await Task.sleep(for: .milliseconds(20)) }
        #expect(state.isEditingDocument)
        press("\u{1b}", keyCode: 53, in: window)
        #expect(asked == [[.document(in: "users")]])
    }

    private func press(_ characters: String, keyCode: UInt16, in window: NSWindow) {
        guard let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
            keyCode: keyCode
        ) else { return }
        _ = window.performKeyEquivalent(with: event)
    }
}

@MainActor
private final class ConnectCount {
    var value = 0
}
