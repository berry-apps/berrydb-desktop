import AppKit
import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryCore
@testable import BerryStore
@testable import BerryUI

/// What the store holds of an editor with a password in it, and what the next
/// connect brings back. The key is in memory.
@MainActor
@Suite("Editors with a password", .serialized)
struct EditorTextSealFlowTests {
    private let typed = "SELECT 1;\n\nALTER ROLE a PASSWORD 'hunter2';  "

    /// Answers in place of a person and keeps what the question named.
    @MainActor
    private final class Asked {
        var items: [UnsavedWork.Item] = []

        func cancel(_ work: UnsavedWork, _ window: NSWindow?, _ reply: @escaping @MainActor (UnsavedWork.Answer) -> Void) {
            items = work.items
            reply(.cancel)
        }
    }

    private func rows(_ fixture: UnsavedWorkFixture, _ profile: ConnectionProfile) throws -> [EditorSessionRecord] {
        try #require(fixture.workspace.store).editorSessions(profileID: profile.id)
    }

    @Test func theTextIsEncryptedAndComesBackAsTyped() async throws {
        try await UnsavedWorkFixture.with(sealKeys: ConnectionSealFlowTests.KeyBox().store) { fixture in
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            let document = try fixture.newEditor(typing: typed)
            #expect(fixture.workspace.persistEditor(document))
            let row = try #require(try rows(fixture, shop).first)
            #expect(row.text.isEmpty && row.sealedText != nil)

            fixture.workspace.disconnect()
            try await fixture.connect(shop)
            #expect(fixture.openTexts == [typed])

            guard case .editor(let restored)? = fixture.workspace.tabs.first else { return }
            restored.text = "SELECT 1"
            #expect(fixture.workspace.persistEditor(restored))
            #expect(try rows(fixture, shop).map(\.text) == ["SELECT 1"])
            #expect(try rows(fixture, shop).map(\.sealedText) == [nil])
        }
    }

    /// MySQL reads double quotes as a string. PostgreSQL reads them as a name,
    /// and so does a text of no engine.
    @Test(arguments: [nil, "postgres", "mongodb"] as [String?])
    func theTextIsReadByTheEngineItWasTypedFor(next: String?) async throws {
        let file = TemporaryStoreFile(), server = StubDatabaseServer()
        defer { file.remove() }
        var shop = server.profile
        shop.driverID = "mysql"
        let store = try BerryStore(path: file.path)
        try store.save(shop)
        var other: ConnectionProfile?
        if let next {
            var profile = server.profile
            profile.driverID = next
            try store.save(profile)
            other = profile
        }
        let window = try server.window(on: file.path, sealKeys: ConnectionSealFlowTests.KeyBox().store)
        await window.connect(profile: shop)
        try #require(window.session?.config.driver == .mysql, "\(window.errorMessage ?? "no session")")
        window.newEditorTab()
        guard case .editor(let document)? = window.activeTab else { throw DriverError.unsupported("no editor opened") }
        document.text = #"CHANGE MASTER TO MASTER_PASSWORD="hunter2""#

        if let other {
            await window.connect(profile: other)
            try #require(window.activeProfileID == other.id, "\(window.errorMessage ?? "not connected")")
        } else {
            window.disconnect()
        }

        let row = try #require(try store.editorSessions(profileID: shop.id).first)
        #expect(row.text.isEmpty && row.sealedText != nil)
        window.disconnect()
    }

    /// The text then counts as unsaved, so closing the window asks, and the
    /// editor says it until the text is stored again.
    @Test func withoutAKeyTheTextIsNotStored() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            let document = try fixture.newEditor(typing: typed)
            #expect(!document.lacksTextKey)
            #expect(!fixture.workspace.persistEditor(document))
            #expect(document.lacksTextKey)
            // The row an editor gets when it opens, still empty.
            #expect(try rows(fixture, shop).map(\.text) == [""])
            #expect(fixture.workspace.persistEditor(try fixture.newEditor(typing: "SELECT password FROM t")))
            #expect(Set(try rows(fixture, shop).map(\.text)) == ["", "SELECT password FROM t"])
            document.text = "SELECT 1"
            #expect(fixture.workspace.persistEditor(document))
            #expect(!document.lacksTextKey)
        }
    }

    @Test func aTextFromAnEarlierVersionIsEncryptedAtTheNextConnect() async throws {
        try await UnsavedWorkFixture.with(sealKeys: ConnectionSealFlowTests.KeyBox().store) { fixture in
            let shop = try await fixture.profile("shop"), store = try #require(fixture.workspace.store)
            for text in [typed, "SELECT 2"] {
                try store.saveEditorSession(EditorSessionRecord(id: UUID(), profileID: shop.id, title: "SQL", text: text))
            }
            try await fixture.connect(shop)
            #expect(Set(fixture.openTexts) == [typed, "SELECT 2"])
            #expect(Set(try rows(fixture, shop).map(\.text)) == ["", "SELECT 2"])
        }
    }

    @Test func deletingTheConnectionNamesTheEncryptedTab() async throws {
        try await UnsavedWorkFixture.with(sealKeys: ConnectionSealFlowTests.KeyBox().store) { fixture in
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            let document = try fixture.newEditor(typing: typed)
            _ = try fixture.newEditor(typing: " ")
            fixture.workspace.disconnect()
            let asked = Asked()
            fixture.workspace.askAboutUnsavedWork = asked.cancel
            fixture.workspace.confirmingDeletion(of: shop)
            #expect(asked.items == [.text(of: document.title)])
        }
    }

    /// The tab is named at each connect, and its row stays until the person
    /// deletes it.
    @Test func aTextThatNoKeyOpensStaysUntilItIsDeleted() async throws {
        try await UnsavedWorkFixture.with(sealKeys: ConnectionSealFlowTests.KeyBox().store) { fixture in
            let shop = try await fixture.profile("shop"), workspace = fixture.workspace
            try await fixture.connect(shop)
            let document = try fixture.newEditor(typing: typed)
            #expect(workspace.persistEditor(document))
            workspace.disconnect()
            try #require(workspace.store).executeForTesting("UPDATE editor_session SET sealedText = x'00'")

            for _ in 0..<2 {
                try await fixture.connect(shop)
                #expect(fixture.openTexts.isEmpty)
                #expect(workspace.unopenedTexts?.isFinal == true)
                #expect(workspace.unopenedTexts?.message.contains("“\(document.title)”") == true)
                #expect(try rows(fixture, shop).map(\.sealedText) == [Data([0])])
                workspace.disconnect()
                #expect(workspace.unopenedTexts == nil)
            }

            try await fixture.connect(shop)
            workspace.delete(try #require(workspace.unopenedTexts))
            #expect(workspace.unopenedTexts == nil)
            #expect(try rows(fixture, shop).isEmpty)
            try await fixture.connect(shop)
            #expect(workspace.unopenedTexts == nil && workspace.storeError == nil)
        }
    }

    /// A Keychain that refused is asked again before a tab is left out.
    @Test func theTextOpensOnceTheKeychainAnswers() async throws {
        let box = ConnectionSealFlowTests.KeyBox()
        try await UnsavedWorkFixture.with(sealKeys: box.store) { fixture in
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            #expect(fixture.workspace.persistEditor(try fixture.newEditor(typing: typed)))
            fixture.workspace.disconnect()

            box.isLocked = true
            let path = fixture.folder.appendingPathComponent("store.sqlite").path
            let window = try WorkspaceViewModel(storePath: path, sealKeys: box.store)
            window.secretReader = { _, _ in nil }
            await window.connect(profile: shop)
            window.connect(after: try #require(window.connectionQuestion), withoutSecrets: true)
            for _ in 0..<500 where window.session == nil || window.isConnecting { try await Task.sleep(for: .milliseconds(10)) }
            let unopened = try #require(window.unopenedTexts)
            #expect(!unopened.isFinal && window.tabs.isEmpty)
            window.delete(unopened)
            #expect(try rows(fixture, shop).map { $0.sealedText != nil } == [true])
            window.disconnect()

            // Unlocked after the connection was checked.
            window.connectionManager = ConnectionManager(driverType: { _ in
                box.isLocked = false
                return SQLiteDriver.self
            })
            await window.connect(profile: shop)
            #expect(window.unopenedTexts == nil)
            #expect(UnsavedWorkFixture(folder: fixture.folder, workspace: window).openTexts == [typed])
            window.disconnect()
        }
    }
}
