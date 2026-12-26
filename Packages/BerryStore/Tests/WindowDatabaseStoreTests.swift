import Foundation
import GRDB
import Testing

@testable import BerryStore

/// What the store keeps apart for the windows of a connection, which can each
/// be on another database of its server.
@Suite("Window database in the store")
struct WindowDatabaseStoreTests {
    private func makeProfile(in store: BerryStore) throws -> ConnectionProfile {
        let profile = ConnectionProfile(driverID: "postgres", name: "Shop", host: "db.example.com", database: "shop")
        try store.save(profile)
        return profile
    }

    @Test func anEditorTextKeepsItsDatabase() throws {
        let store = try BerryStore(path: ":memory:")
        let profile = try makeProfile(in: store)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        try store.saveEditorSession(EditorSessionRecord(
            id: UUID(), profileID: profile.id, title: "Own", text: "SELECT 1", updatedAt: start
        ))
        try store.saveEditorSession(EditorSessionRecord(
            id: UUID(), profileID: profile.id, title: "Other", text: "SELECT 2", updatedAt: start.addingTimeInterval(1),
            databaseName: "archive"
        ))

        #expect(try store.editorSessions(profileID: profile.id).map(\.databaseName) == [nil, "archive"])
    }

    /// A store can have run `v230-schema-comparison` before this
    /// build adds the column.
    @Test func v220RunsOnAStoreThatHasALaterMigration() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("window-database-\(UUID().uuidString).sqlite").path
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        let id = UUID()
        do {
            let store = try BerryStore(path: path)
            let profile = try makeProfile(in: store)
            try store.saveEditorSession(EditorSessionRecord(id: id, profileID: profile.id, title: "Kept", text: "SELECT 1"))
            try store.executeForTesting("ALTER TABLE editor_session DROP COLUMN databaseName")
            try store.executeForTesting("DELETE FROM grdb_migrations WHERE identifier = 'v220-editor-session-database'")
        }

        _ = try BerryStore(path: path)

        let queue = try DatabaseQueue(path: path)
        let applied = try queue.read { try String.fetchSet($0, sql: "SELECT identifier FROM grdb_migrations") }
        #expect(applied.isSuperset(of: ["v220-editor-session-database", "v230-schema-comparison"]))
        let kept = try queue.read { try EditorSessionRecord.fetchAll($0) }
        #expect(kept.map(\.id) == [id] && kept.map(\.databaseName) == [nil])
    }

    @Test func theHistoryOfOneDatabase() throws {
        let store = try BerryStore(path: ":memory:")
        let profile = try makeProfile(in: store)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let ran: [(sql: String, database: String?)] = [
            ("SELECT 'old'", nil), ("SELECT 'shop'", "shop"), ("SELECT 'archive'", "archive"),
        ]
        for (index, statement) in ran.enumerated() {
            try store.record(QueryHistoryEntry(
                profileID: profile.id, sql: statement.sql, startedAt: start.addingTimeInterval(Double(index)),
                durationMS: 1, status: "success", databaseName: statement.database
            ))
        }
        func texts(_ database: HistoryDatabase?, search: String? = nil) throws -> [String] {
            try store.history(for: .profile(profile.id), search: search, in: database).map(\.sql)
        }

        #expect(try texts(nil).count == 3)
        #expect(try texts(HistoryDatabase("archive", includesUnknown: false)) == ["SELECT 'archive'"])
        #expect(try texts(HistoryDatabase("shop", includesUnknown: true)) == ["SELECT 'shop'", "SELECT 'old'"])
        #expect(try texts(HistoryDatabase("shop", includesUnknown: true), search: "old") == ["SELECT 'old'"])
    }
}
