import BerryStore
import Foundation
import Testing

@testable import BerryUI

/// The line in the settings about data of connections deleted earlier.
@MainActor
@Suite("Data of connections deleted earlier")
struct LeftoverDataTests {
    private func record(_ sql: String, for id: UUID?, in store: BerryStore) throws {
        try store.record(QueryHistoryEntry(profileID: id, sql: sql, startedAt: Date(), durationMS: 1, status: "ok"))
    }

    /// Opening a window or the settings deletes nothing.
    @Test func itIsCountedAndGoesOnlyOnRequest() async throws {
        let file = TemporaryStoreFile()
        defer { file.remove() }
        let shop = ConnectionProfile(driverID: "postgres", name: "shop"), gone = UUID()
        let workspace = try WorkspaceViewModel(storePath: file.path)
        let store = try #require(workspace.store)
        try store.save(shop)
        // `QueryService.historySink` is process-wide, so a statement of a test
        // that runs beside this one can end up in this store, also under a
        // connection that the store does not have.
        let sql = "SELECT '\(gone)'"
        for id in [shop.id, gone, nil] { try record(sql, for: id, in: store) }

        let leftover = LeftoverData(), url = URL(fileURLWithPath: file.path)
        await leftover.find { url }
        let found = try #require(leftover.rows)
        #expect(found.connections.contains(gone) && !found.connections.contains(shop.id))
        #expect(found.contents.statements >= 1)
        #expect(try store.contents(ofConnection: gone).statements == 1)

        await leftover.delete()
        #expect(leftover.rows == nil && leftover.failure == nil && !leftover.isDeleting)
        #expect(try store.contents(ofConnection: gone).statements == 0)
        #expect(try store.contents(ofConnection: shop.id).statements == 1)
        #expect(try store.history(for: .all, search: sql).count == 2)
    }

    @Test func aStoreThatIsNotThereIsNotMade() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite")
        let leftover = LeftoverData()
        await leftover.find { url }
        #expect(leftover.rows == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func theQuestionNamesWhatGoes() throws {
        let english = try #require(berryModuleBundle.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)))
        var contents = ConnectionContents()
        (contents.statements, contents.conversations) = (12, 3)
        let lines = UnsavedWorkAlert.text(forDeletingLeftovers: contents, bundle: english).components(separatedBy: "\n")
        #expect(lines.contains("• Statements in the history: 12"))
        #expect(lines.contains("• Conversations with the assistant: 3"))
        #expect(!lines.contains { $0.contains("Artifacts") })
    }
}
