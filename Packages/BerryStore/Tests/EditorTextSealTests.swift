import CryptoKit
import Foundation
import GRDB
import Testing

@testable import BerryStore

/// The text of an open tab that holds a password.
@Suite("Encrypted texts of editors")
struct EditorTextSealTests {
    private let key = SymmetricKey(size: .bits256)
    private let text = "ALTER ROLE a PASSWORD 'hunter2';\r\n-- mật khẩu\u{0} 🔑\n"

    private func record(_ text: String) -> EditorSessionRecord {
        EditorSessionRecord(id: UUID(), profileID: UUID(), title: "SQL 1", text: text, rowLimit: 50, databaseName: "shop")
    }

    @Test func aTextComesBackAsItWasTyped() throws {
        let store = try BerryStore(path: ":memory:")
        var sealed = record(text)
        try sealed.sealText(key: key)
        try store.saveEditorSession(sealed)

        let kept = try #require(try store.editorSessions(profileID: sealed.profileID).first)
        #expect(kept.text.isEmpty && kept.sealedText?.range(of: Data("hunter2".utf8)) == nil)
        #expect(kept.openedText(key: key).map { Array($0.utf8) } == Array(text.utf8))
        #expect(kept.title == "SQL 1" && kept.rowLimit == 50 && kept.databaseName == "shop")
    }

    @Test func onlyTheKeyAndTheTabItselfOpenIt() throws {
        var sealed = record(text)
        try sealed.sealText(key: key)
        #expect(sealed.openedText(key: nil) == nil)
        #expect(sealed.openedText(key: SymmetricKey(size: .bits256)) == nil)
        var other = record("")
        other.sealedText = sealed.sealedText
        #expect(other.openedText(key: key) == nil)
        sealed.sealedText?[20] ^= 1
        #expect(sealed.openedText(key: key) == nil)
    }

    /// A build without the column saves the text beside what is there.
    @Test func aTextThatIsThereCounts() throws {
        #expect(record("SELECT 1").openedText(key: nil) == "SELECT 1")
        #expect(record("").openedText(key: nil) == "")
        var both = record(text)
        try both.sealText(key: key)
        both.text = "SELECT 2"
        #expect(both.openedText(key: key) == "SELECT 2")
    }

    /// SQLite can leave copies of the earlier text in the file, which go at
    /// the next start. A store that is opened before does not wait for that.
    @Test func anEarlierTextLeavesTheFile() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("editor-text-\(UUID().uuidString).sqlite").path
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        func pendingTasks(_ store: BerryStore) throws -> [String] {
            try store.fetchForTesting("SELECT task FROM store_maintenance").map { $0["task"] }
        }
        var earlier = record(text)
        do {
            let store = try BerryStore(path: path)
            try store.saveEditorSession(earlier)
            #expect(try pendingTasks(store).isEmpty)
            try earlier.sealText(key: key)
            try store.replaceEditorText(with: earlier)
            #expect(try pendingTasks(store) == ["erase-masked-passwords"])
            #expect(try pendingTasks(BerryStore(path: path)) == ["erase-masked-passwords"])
        }
        BerryStore.openedPaths.withLock { _ = $0.remove(path) }
        let store = try BerryStore(path: path)
        #expect(try pendingTasks(store).isEmpty)
        for suffix in ["", "-wal"] {
            #expect(FileManager.default.contents(atPath: path + suffix)?.range(of: Data("hunter2".utf8)) == nil)
        }
        #expect(try store.editorSessions(profileID: earlier.profileID).first?.openedText(key: key) == text)
    }

    @Test func textsFromBeforeTheColumnStay() throws {
        var configuration = Configuration()
        configuration.prepareDatabase { db in try SQLiteVecExtension.install(into: db) }
        let queue = try DatabaseQueue(path: ":memory:", configuration: configuration)
        try BerryStore.migrator.migrate(queue, upTo: "v245-mask-artifact-passwords")
        let id = UUID()
        try queue.write { db in
            try db.execute(
                sql: "INSERT INTO editor_session (id, title, text, updatedAt) VALUES (?, 'SQL 1', ?, ?)", arguments: [id, "SELECT 1", Date()]
            )
        }
        try BerryStore.migrator.migrate(queue)
        let kept = try queue.read { try EditorSessionRecord.fetchAll($0) }
        #expect(kept.map(\.id) == [id] && kept.map(\.text) == ["SELECT 1"] && kept.map(\.sealedText) == [nil])
    }
}
