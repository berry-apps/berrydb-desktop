import Foundation
import GRDB
import Testing

@testable import BerryStore

/// What was read for an answer is kept beside its text.
@Suite("What was read for an answer, in the store")
struct AnswerReadsColumnTests {
    private let thread = AIThreadRecord(dialect: "postgres", createdAt: Date(), updatedAt: Date())
    private let reads = #"{"calls":[],"leftOut":0}"#

    private func message(_ role: String, _ content: String, reads: String? = nil) -> AIMessageRecord {
        AIMessageRecord(threadID: thread.id, seq: 0, role: role, content: content, createdAt: Date(), readsJSON: reads)
    }

    private func makeStore() throws -> BerryStore {
        let store = try BerryStore(path: ":memory:")
        try store.saveAIThread(thread)
        return store
    }

    private func append(to store: BerryStore) async throws -> [AIMessageRecord] {
        try await store.appendAITurnAsync(
            threadID: thread.id, messages: [message("user", "how many orders?"), message("assistant", "42", reads: reads)],
            titleIfUntitled: nil, updatedAt: Date()
        )
    }

    @Test func itIsReadBackWithTheAnswer() async throws {
        let store = try makeStore()
        let appended = try await append(to: store)
        #expect(appended.map(\.readsJSON) == [nil, reads])
        let shown = try store.activeAIMessages(threadID: thread.id)
        #expect(shown.map(\.readsJSON) == [nil, reads])
    }

    @Test func itIsDeletedWithTheConversation() async throws {
        let store = try makeStore()
        _ = try await append(to: store)
        try store.deleteAIThread(id: thread.id)
        let left = try await store.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM ai_message WHERE readsJSON IS NOT NULL")
        }
        #expect(left == 0)
    }

    /// An answer with it goes to a later turn like one without, by its text.
    @Test func itDoesNotChangeWhatMayBeSent() async throws {
        let store = try makeStore()
        _ = try await append(to: store)
        let sent = try await store.activeAIRecentMessagesAsync(threadID: thread.id, limit: 10)
        #expect(sent.map(\.content) == ["how many orders?", "42"])
        #expect(message("assistant", "42", reads: reads).isForCloud)
    }

    @Test func anAnswerOfAnEarlierVersionHasNone() throws {
        let path = NSTemporaryDirectory() + "berry-answer-reads-\(UUID().uuidString).sqlite"
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        do {
            let queue = try DatabaseQueue(path: path, configuration: BerryStoreMigrationRecoveryTests.configuration)
            let names = BerryStore.migrator.migrations
            let index = try #require(names.firstIndex(of: "v256-answer-reads"))
            try BerryStore.migrator.migrate(queue, upTo: names[index - 1])
            try queue.write { db in
                try thread.insert(db)
                try db.execute(
                    sql: "INSERT INTO ai_message (id, threadID, seq, role, content, createdAt) VALUES (?, ?, 0, 'assistant', '42', ?)",
                    arguments: [UUID(), thread.id, Date()]
                )
            }
        }
        let store = try BerryStore(path: path)
        let old = try store.aiMessages(threadID: thread.id)
        #expect(old.map(\.content) == ["42"] && old.map(\.readsJSON) == [nil])

        var next = message("assistant", "43", reads: reads)
        next.seq = 1
        try store.appendAIMessage(next)
        #expect(try store.aiMessages(threadID: thread.id).map(\.readsJSON) == [nil, reads])
    }
}
