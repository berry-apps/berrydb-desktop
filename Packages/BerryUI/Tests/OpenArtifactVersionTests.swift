import BerryAI
import BerryCore
import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryUI

/// `WorkspaceViewModel.openArtifact(id:version:)`: an answer opens the result
/// it is about, whatever ran in the tab since.
///
/// Serialized: the tests with a connection register the SQLite driver in the process-wide
/// registry, like the other suites that open a database.
@MainActor
@Suite("Opening one version of an artifact", .serialized)
struct OpenArtifactVersionTests {
    /// A workspace without a connection, and an artifact in its store.
    @MainActor
    private struct Kept {
        let file = TemporaryStoreFile()
        let workspace: WorkspaceViewModel
        let store: BerryStore
        let artifact: Artifact

        init(_ kind: Artifact.Kind = .editorTab, objectRef: String? = nil) throws {
            let workspace = try WorkspaceViewModel(storePath: file.path)
            self.workspace = workspace
            store = try #require(workspace.store)
            artifact = Artifact(profileID: UUID(), kind: kind, title: "Orders", objectRef: objectRef)
            try store.saveArtifact(artifact)
        }

        /// Adds a run of `sql` that gave one row with `value`.
        func add(_ sql: String, gave value: String? = nil) throws {
            try store.appendArtifactVersion(
                artifactID: artifact.id, payload: sql,
                resultSnapshotJSON: value.map { #"{"columns":["n"],"rows":[["\#($0)"]],"truncated":false}"# }
            )
        }

        func open(_ version: Int) -> OpenedResult { workspace.openArtifact(id: artifact.id, version: version) }

        func editor() throws -> EditorDocument {
            guard case .editor(let document)? = workspace.activeTab else {
                throw DriverError.unsupported("no editor is in front")
            }
            return document
        }
    }

    private func rows(of document: EditorDocument) async throws -> [[BerryValue]] {
        let result = try #require(document.results.last)
        await result.buffer.waitUntilFinished()
        return result.buffer.rows
    }

    // MARK: - An older version

    @Test func anOlderVersionOpensBesideTheLinkedTab() async throws {
        let kept = try Kept()
        defer { kept.file.remove() }
        try kept.add("SELECT 1", gave: "1")
        try kept.add("SELECT 2", gave: "2")
        kept.workspace.openArtifact(kept.artifact)
        let linked = try kept.editor()
        linked.text = "SELECT 2 -- mine"

        #expect(kept.open(1) == .opened)

        let opened = try kept.editor()
        #expect(opened !== linked)
        #expect(opened.text == "SELECT 1")
        #expect(try await rows(of: opened) == [[.text("1")]])
        #expect(opened.artifactID == nil)
        #expect(opened.title != linked.title && opened.title.hasPrefix("Orders"))
        #expect(!opened.isDirty)
        #expect(linked.text == "SELECT 2 -- mine")
        #expect(try await rows(of: linked) == [[.text("2")]])
        #expect(linked.artifactID == kept.artifact.id)
    }

    @Test func openingItAgainBringsItsTabToTheFront() throws {
        let kept = try Kept()
        defer { kept.file.remove() }
        for number in 1...3 { try kept.add("SELECT \(number)", gave: "\(number)") }
        #expect(kept.open(1) == .opened)
        let first = kept.workspace.activeTabID
        #expect(kept.open(2) == .opened)
        #expect(kept.workspace.activeTabID != first)

        #expect(kept.open(1) == .opened)

        #expect(kept.workspace.activeTabID == first)
        #expect(kept.workspace.tabs.count == 2)
    }

    /// The tab was edited, so it is not what the answer is about any more,
    /// and the text in it is the person's.
    @Test func anEditedTabStaysAndTheVersionOpensAnew() throws {
        let kept = try Kept()
        defer { kept.file.remove() }
        try kept.add("SELECT 1", gave: "1")
        try kept.add("SELECT 2", gave: "2")
        #expect(kept.open(1) == .opened)
        let edited = try kept.editor()
        edited.text = "SELECT 10"

        #expect(kept.open(1) == .opened)

        #expect(try kept.editor() !== edited)
        #expect(try kept.editor().text == "SELECT 1")
        #expect(edited.text == "SELECT 10")
        #expect(kept.workspace.tabs.count == 2)
    }

    @Test func aClosedTabIsOpenedAnew() throws {
        let kept = try Kept()
        defer { kept.file.remove() }
        try kept.add("SELECT 1", gave: "1")
        try kept.add("SELECT 2", gave: "2")
        #expect(kept.open(1) == .opened)
        kept.workspace.closeTab(id: try #require(kept.workspace.activeTabID))

        #expect(kept.open(1) == .opened)

        #expect(kept.workspace.tabs.count == 1)
        #expect(try kept.editor().text == "SELECT 1")
    }

    @Test(arguments: [Artifact.Kind.mongoShell, .qdrantQuery, .elasticsearchQuery])
    func aVersionOfAnotherStoreOpensInATabOfItsKind(kind: Artifact.Kind) throws {
        let kept = try Kept(kind)
        defer { kept.file.remove() }
        let text = kind == .mongoShell ? "db.orders.find()" : #"{"index":"orders","collection":"orders"}"#
        try kept.add(text)
        try kept.add(kind == .mongoShell ? "db.users.find()" : #"{"index":"users","collection":"users"}"#)

        #expect(kept.open(1) == .opened)
        let opened = try #require(kept.workspace.activeTab)
        #expect(kept.workspace.activeArtifactPayload == text)
        #expect(kept.workspace.artifactID(forTab: opened.id) == nil)
        let holdsKind = switch opened {
        case .mongoShell: kind == .mongoShell
        case .qdrantQuery: kind == .qdrantQuery
        case .elasticsearchQuery: kind == .elasticsearchQuery
        default: false
        }
        #expect(holdsKind)

        #expect(kept.open(1) == .opened)
        #expect(kept.workspace.tabs.count == 1)
    }

    // MARK: - The newest version

    @Test func theNewestVersionOpensLinkedAndIsFoundAgain() async throws {
        let kept = try Kept()
        defer { kept.file.remove() }
        try kept.add("SELECT 1", gave: "1")
        try kept.add("SELECT 2", gave: "2")

        #expect(kept.open(2) == .opened)

        let document = try kept.editor()
        #expect(document.artifactID == kept.artifact.id)
        #expect(document.title == "Orders")
        #expect(try await rows(of: document) == [[.text("2")]])

        kept.workspace.newEditorTab()
        #expect(kept.open(2) == .opened)
        #expect(try kept.editor() === document)
        #expect(kept.workspace.tabs.count == 2)
    }

    /// The assistant writes a statement into a tab and runs it: the tab has
    /// the text, and the rows are only with the version.
    @Test func theTabWithTheStatementIsGivenTheStoredRows() async throws {
        let kept = try Kept()
        defer { kept.file.remove() }
        try kept.add("SELECT 1", gave: "1")
        kept.workspace.newEditorTab(text: "SELECT 1;\n")
        let document = try kept.editor()
        kept.workspace.setArtifactID(kept.artifact.id, forTab: try #require(kept.workspace.activeTabID))

        #expect(kept.open(1) == .opened)

        #expect(try kept.editor() === document)
        #expect(try await rows(of: document) == [[.text("1")]])
        #expect(document.text == "SELECT 1;\n")
        #expect(kept.workspace.tabs.count == 1)
    }

    /// The assistant wrote the statement and then ran another one.
    @Test func theLinkedTabIsTheOneOfAnOlderVersionThatItHolds() async throws {
        let kept = try Kept()
        defer { kept.file.remove() }
        try kept.add("SELECT 1")
        try kept.add("SELECT 2", gave: "2")
        kept.workspace.newEditorTab(text: "SELECT 1")
        let linked = try kept.editor()
        kept.workspace.setArtifactID(kept.artifact.id, forTab: try #require(kept.workspace.activeTabID))
        kept.workspace.newEditorTab()

        #expect(kept.open(1) == .opened)
        #expect(try kept.editor() === linked)
        #expect(linked.results.isEmpty && kept.workspace.tabs.count == 2)

        // The other one is not in the tab, so it gets its own.
        #expect(kept.open(2) == .opened)
        let other = try kept.editor()
        #expect(other !== linked && other.text == "SELECT 2" && linked.text == "SELECT 1")
        #expect(try await rows(of: other) == [[.text("2")]])
    }

    @Test func otherResultsInTheLinkedTabStay() async throws {
        let kept = try Kept()
        defer { kept.file.remove() }
        try kept.add("SELECT 1", gave: "1")
        kept.workspace.newEditorTab(text: "SELECT 1")
        let linked = try kept.editor()
        kept.workspace.setArtifactID(kept.artifact.id, forTab: try #require(kept.workspace.activeTabID))
        linked.loadSnapshotResults([(sql: "SELECT 1", columns: ["n"], rows: [["later"]])])

        #expect(kept.open(1) == .opened)

        #expect(try kept.editor() !== linked)
        #expect(try await rows(of: kept.editor()) == [[.text("1")]])
        #expect(try await rows(of: linked) == [[.text("later")]])
    }

    @Test func anotherTextInTheLinkedTabStays() throws {
        let kept = try Kept()
        defer { kept.file.remove() }
        try kept.add("SELECT 1", gave: "1")
        kept.workspace.openArtifact(kept.artifact)
        let linked = try kept.editor()
        linked.text = "DELETE FROM orders"

        #expect(kept.open(1) == .opened)

        #expect(linked.text == "DELETE FROM orders")
        #expect(try kept.editor().text == "SELECT 1")
        // Two tabs of one artifact would both add their runs to it.
        #expect(try kept.editor().artifactID == nil)
    }

    /// Rows that could not be kept leave the statement, which still opens.
    @Test(arguments: [nil, "{}", "not JSON"] as [String?])
    func aVersionWithoutRowsOpensItsStatement(stored: String?) throws {
        let kept = try Kept()
        defer { kept.file.remove() }
        try kept.store.appendArtifactVersion(artifactID: kept.artifact.id, payload: "SELECT 1", resultSnapshotJSON: stored)

        #expect(kept.open(1) == .opened)
        #expect(try kept.editor().text == "SELECT 1")
        #expect(try kept.editor().results.isEmpty)

        #expect(kept.open(1) == .opened)
        #expect(kept.workspace.tabs.count == 1)
    }

    // MARK: - Nothing to open

    @Test func aVersionPastTheLimitIsNoLongerKept() throws {
        let kept = try Kept()
        defer { kept.file.remove() }
        for number in 0...BerryStore.artifactVersionCap { try kept.add("SELECT \(number)") }

        #expect(kept.open(1) == .noLongerKept)
        #expect(kept.workspace.tabs.isEmpty)
        #expect(kept.open(2) == .opened)
    }

    @Test func aDeletedArtifactIsNoLongerKept() throws {
        let kept = try Kept()
        defer { kept.file.remove() }
        try kept.add("SELECT 1", gave: "1")
        kept.workspace.deleteArtifact(id: kept.artifact.id)

        #expect(kept.open(1) == .noLongerKept)
        #expect(kept.workspace.tabs.isEmpty)
    }

    @Test(arguments: [Artifact.Kind.other, .unknown("diagram"), .table, .view, .function, .trigger])
    func whatHasNoTabToOpenIsNotFound(kind: Artifact.Kind) throws {
        let kept = try Kept(kind, objectRef: "main.table.gone")
        defer { kept.file.remove() }
        try kept.add("SELECT 1")

        #expect(kept.open(1) == .notFound)
        #expect(kept.workspace.tabs.isEmpty)
    }

    // MARK: - With a connection

    /// A table has no versions: the number is of no account.
    @Test func aTableOpensAsItIsNow() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            let object = try #require(workspace.objects.first { $0.name == "t" })
            let artifact = Artifact(
                profileID: try #require(workspace.activeProfileID), kind: .table, title: "t", objectRef: object.id
            )
            try workspace.store?.saveArtifact(artifact)

            #expect(workspace.openArtifact(id: artifact.id, version: 1) == .opened)

            guard case .table(let state)? = workspace.activeTab else {
                Issue.record("the table did not open")
                return
            }
            #expect(state.object.id == object.id)
        }
    }

    @Test func anArtifactOfAnotherConnectionIsNotOpened() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            let artifact = Artifact(profileID: UUID(), kind: .editorTab, title: "Elsewhere")
            try workspace.store?.saveArtifact(artifact)
            try workspace.store?.appendArtifactVersion(artifactID: artifact.id, payload: "DELETE FROM t")

            #expect(workspace.openArtifact(id: artifact.id, version: 1) == .notFound)
            #expect(workspace.tabs.isEmpty)
        }
    }

    /// A version is kept without the passwords that the tab has.
    @Test func theTabWithThePasswordIsTheOneOfTheMaskedVersion() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            let store = try #require(workspace.store)
            let typed = "ALTER ROLE a PASSWORD 'hunter2';\n"
            let document = try fixture.newEditor(typing: typed)
            let tabID = try #require(workspace.activeTabID), count = workspace.tabs.count
            let artifact = Artifact(profileID: try #require(workspace.activeProfileID), kind: .editorTab, title: "Role")
            try store.saveArtifact(artifact)
            let kept = "ALTER ROLE a PASSWORD '\(SQLSecretRedactor.mask)'"
            try store.appendArtifactVersion(artifactID: artifact.id, payload: kept)
            workspace.setArtifactID(artifact.id, forTab: tabID)
            workspace.newEditorTab()

            #expect(workspace.openArtifact(id: artifact.id, version: 1) == .opened)
            #expect(workspace.activeTabID == tabID && workspace.tabs.count == count + 1)
            #expect(document.text == typed)

            // Another statement is another one with its password masked too.
            document.text = "ALTER ROLE b PASSWORD 'hunter2'"
            #expect(workspace.openArtifact(id: artifact.id, version: 1) == .opened)
            let opened = workspace.activeTabID
            #expect(opened != tabID && workspace.activeArtifactPayload == kept)
            #expect(workspace.openArtifact(id: artifact.id, version: 1) == .opened)
            #expect(workspace.activeTabID == opened && workspace.tabs.count == count + 2)
        }
    }

    /// The assistant adds each run to the artifact of the tab in front.
    @Test func aRunInTheTabOfAnOlderVersionStartsAnArtifactOfItsOwn() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            let store = try #require(workspace.store)
            let profileID = try #require(workspace.activeProfileID)
            let artifact = Artifact(profileID: profileID, kind: .editorTab, title: "Orders")
            try store.saveArtifact(artifact)
            try store.appendArtifactVersion(artifactID: artifact.id, payload: "SELECT 1")
            try store.appendArtifactVersion(artifactID: artifact.id, payload: "SELECT 2")
            #expect(workspace.openArtifact(id: artifact.id, version: 1) == .opened)
            let tabID = try #require(workspace.activeTabID)

            let executor = QueryToolExecutor(
                session: workspace.session, gate: ApprovingGate(), onPropose: { _, _ in },
                readActiveTab: { workspace.activeTabSnapshot() }, store: store, profileID: profileID,
                resolveArtifactID: { workspace.artifactID(forTab: $0) },
                linkArtifact: { workspace.setArtifactID($1, forTab: $0) }
            )
            let outcome = await executor.execute(AIToolCall(id: "c", name: "run_sql", args: ["sql": "SELECT 3 AS n"]))

            #expect(outcome.status == "ok")
            #expect(try store.artifactVersions(artifactID: artifact.id).map(\.payload) == ["SELECT 1", "SELECT 2"])
            let own = try #require(workspace.artifactID(forTab: tabID))
            #expect(own != artifact.id)
            #expect(try store.artifactVersions(artifactID: own).map(\.payload) == ["SELECT 3 AS n"])
        }
    }
}

@MainActor
private final class ApprovingGate: AIApprovalGate {
    func approve(sql: String, danger: DangerLevel, autoApprovable: Bool) async -> Bool { true }
}
