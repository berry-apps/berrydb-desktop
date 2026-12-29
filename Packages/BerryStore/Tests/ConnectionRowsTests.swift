import Foundation
import GRDB
import Testing

@testable import BerryStore

/// What goes with a deleted connection, and what stays.
@Suite("Rows of a connection")
struct ConnectionRowsTests {
    private let now = Date(timeIntervalSince1970: 1_000)

    private func store(_ profiles: ConnectionProfile...) throws -> BerryStore {
        let store = try BerryStore(path: ":memory:")
        for profile in profiles { try store.save(profile) }
        return store
    }

    /// One row in every table that is not empty in use, for the connection
    /// with `id`, and a conversation about another database of its server.
    private func fill(_ store: BerryStore, for id: UUID) throws {
        try store.record(QueryHistoryEntry(profileID: id, sql: "SELECT 1", startedAt: now, durationMS: 1, status: "ok"))
        try store.recordSnapshotIfChanged(SchemaSnapshotRecord(profileID: id, takenAt: now, digest: "d", payload: "[]"))
        try store.saveEditorSession(EditorSessionRecord(id: UUID(), profileID: id, title: "a", text: "SELECT 1"))
        try store.recordWorkspaceAction(WorkspaceActionRecord(profileID: id, kind: "open", description: "a"))
        try store.saveAISetting(AIConnectionSetting(
            profileID: id, aiEnabled: true, allowSampleRows: false, autoApproveSelects: true, consentGiven: true
        ))
        try store.recordRecommendationFeedback(
            RecommendationFeedbackRecord(profileID: id, insightID: "i", action: .dismissed, ts: now)
        )
        try store.saveQueryReplaySnapshot(
            QueryReplaySnapshotRecord(profileID: id, queryHash: "h", sql: "SELECT 1", ts: now, durationMS: 1)
        )
        try store.saveDailyReview(DailyReviewRecord(profileID: id, generatedAt: now, summaryJSON: "{}", place: "a"))
        try store.saveRuntimeMetrics([RuntimeMetricRecord(profileID: id, ts: now, metric: "m", value: 1)])
        let artifact = Artifact(profileID: id, kind: .editorTab, title: "a")
        try store.saveArtifact(artifact)
        _ = try store.appendArtifactVersion(artifactID: artifact.id, payload: "SELECT 1")
        try store.saveSavedQuery(SavedQuery(profileID: id, name: "Orders", sql: "SELECT 2", folder: "Shop"))
        for key in [id.uuidString, "\(id.uuidString)/archive"] {
            let thread = AIThreadRecord(dialect: "postgres", connectionKey: key, createdAt: now, updatedAt: now)
            try store.saveAIThread(thread)
            try store.appendAIMessage(AIMessageRecord(threadID: thread.id, seq: 1, role: "user", content: "hi", createdAt: now))
            let vector: [Float] = Array(repeating: 0.1, count: BerryStore.aiMessageEmbeddingDimension)
            try store.saveAIMessageEmbedding(threadID: thread.id, seq: 1, vector: vector)
            try store.savePendingReportDraft(
                AIPendingReportDraftRecord(threadID: thread.id, text: "t", attachContext: true, createdAt: now)
            )
        }
        try store.write { db in
            try db.execute(sql: "INSERT INTO schema_graph_state (profileID) VALUES (?)", arguments: [id])
        }
    }

    private static let filled = BerryStore.connectionTables + [
        "artifact_version", "ai_thread", "ai_message", "ai_message_embedding", "ai_pending_report_draft", "schema_graph_state",
    ]

    private func counts(_ store: BerryStore) throws -> [String: Int] {
        try store.read { db in
            var counts: [String: Int] = [:]
            for table in Self.filled { counts[table] = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)") }
            return counts
        }
    }

    @Test func everythingKeptForAConnectionGoesWithIt() throws {
        let shop = ConnectionProfile(driverID: "postgres", name: "shop"), blog = ConnectionProfile(driverID: "postgres", name: "blog")
        let store = try self.store(shop, blog)
        try fill(store, for: blog.id)
        let ofBlog = try counts(store)
        #expect(ofBlog.values.allSatisfy { $0 > 0 })
        try fill(store, for: shop.id)

        try store.deleteProfile(id: shop.id)

        #expect(try counts(store) == ofBlog)
        #expect(try store.allProfiles().map(\.id) == [blog.id])
        #expect(try store.history(for: .profile(shop.id)).isEmpty)
        #expect(try store.aiThreads(connectionKey: "\(blog.id.uuidString)/archive").count == 1)
    }

    /// A person wrote and named them. The folder says where they are from.
    @Test func savedQueriesStayAndAreOfferedEverywhere() throws {
        let shop = ConnectionProfile(driverID: "postgres", name: "shop"), blog = ConnectionProfile(driverID: "postgres", name: "blog")
        let store = try self.store(shop, blog)
        let query = SavedQuery(profileID: shop.id, name: "Orders", sql: "SELECT 2")
        try store.saveSavedQuery(query)
        try store.saveSavedQuery(SavedQuery(profileID: shop.id, name: "Sum", sql: "SELECT 3", folder: "Reports"))
        #expect(try store.savedQueries(profileID: blog.id).isEmpty)

        try store.deleteProfile(id: shop.id)

        let found = try store.savedQueries(profileID: blog.id)
        #expect(found.map(\.name) == ["Sum", "Orders"])
        #expect(found.map(\.folder) == ["Reports (shop)", "shop"])
        #expect(found.allSatisfy { $0.profileID == shop.id })
        #expect(found.last?.id == query.id && found.last?.sql == "SELECT 2")
        #expect(try store.savedQueries(profileID: nil).count == 2)
    }

    @Test func theQuestionCountsWhatIsKept() throws {
        let shop = ConnectionProfile(driverID: "postgres", name: "shop"), blog = ConnectionProfile(driverID: "postgres", name: "blog")
        let store = try self.store(shop, blog)
        try fill(store, for: shop.id)
        try store.addDiagram(SavedDiagram(profileID: shop.id, name: "a", database: "shop", content: Data()))
        _ = try store.addSchemaPoint(
            profileID: shop.id, name: "a", note: "", takenAt: now, coverageJSON: "{}", copy: "schema", limit: 1_000
        )
        let name = SchemaAnnotationRecord(
            profileID: shop.id, name: "orders", kind: "table", field: "displayName", value: "Orders", state: "confirmed", source: "person",
            changedAt: now
        )
        try store.changeSchemaAnnotations(profileID: shop.id, catalog: nil) { _ in (save: [name], delete: [], result: ()) }

        var expected = ConnectionContents()
        expected.statements = 1
        expected.results = 1
        expected.plans = 1
        expected.diagrams = 1
        expected.schemaPoints = 1
        expected.annotations = 1
        expected.conversations = 2
        expected.savedQueries = 1
        #expect(try store.contents(ofConnection: shop.id) == expected)
        #expect(try store.contents(ofConnection: blog.id) == ConnectionContents())
    }

    /// Counting leaves everything where it is.
    @Test func rowsOfMissingConnectionsAreCountedAndGoOnlyWhenAskedTo() throws {
        let blog = ConnectionProfile(driverID: "postgres", name: "blog")
        let store = try self.store(blog)
        try fill(store, for: blog.id)
        // A file that was opened without being saved.
        try store.record(QueryHistoryEntry(profileID: nil, sql: "SELECT 0", startedAt: now, durationMS: 1, status: "ok"))
        try store.saveEditorSession(EditorSessionRecord(id: UUID(), profileID: nil, title: "a", text: "SELECT 0"))
        for key in [nil, "another kind of key"] {
            try store.saveAIThread(AIThreadRecord(dialect: "sqlite", connectionKey: key, createdAt: now, updatedAt: now))
        }
        #expect(try store.leftoverRows() == nil)
        let kept = try counts(store)

        let gone: Set<UUID> = [UUID(), UUID()]
        for id in gone { try fill(store, for: id) }
        let filled = try counts(store)
        let leftover = try #require(try store.leftoverRows())
        #expect(leftover.connections == gone)
        #expect(leftover.contents.statements == 2 && leftover.contents.conversations == 4)
        #expect(try counts(store) == filled)

        try store.deleteLeftoverRows(of: leftover.connections)
        #expect(try counts(store) == kept)
        #expect(try store.leftoverRows() == nil)
        let queries = try store.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM saved_query") }
        #expect(queries == 3, "the saved queries stay")
    }

    /// A list of connections that is empty says nothing about which of them
    /// were deleted.
    @Test func aStoreWithoutConnectionsKeepsItsRows() throws {
        let store = try self.store(), id = UUID()
        try fill(store, for: id)
        let filled = try counts(store)
        #expect(try store.leftoverRows() == nil)
        try store.deleteLeftoverRows(of: [id])
        #expect(try counts(store) == filled)
    }

    @Test func onlyTheRowsThatWereShownGo() throws {
        let blog = ConnectionProfile(driverID: "postgres", name: "blog"), back = ConnectionProfile(driverID: "postgres", name: "back")
        let store = try self.store(blog)
        let shown = UUID(), later = UUID()
        for id in [shown, back.id] { try fill(store, for: id) }
        let connections = try #require(try store.leftoverRows()).connections
        try fill(store, for: later)
        try store.save(back)

        try store.deleteLeftoverRows(of: connections)

        #expect(try store.leftoverRows()?.connections == [later])
        #expect(try store.contents(ofConnection: back.id).statements == 1)
    }

    /// A table that a later version adds has to be named in one of the lists,
    /// or be tied to the connection by a foreign key.
    @Test func everyTableOfAConnectionIsAccountedFor() throws {
        let store = try self.store()
        let handled = Set(BerryStore.connectionTables + BerryStore.schemaTables + ["saved_query", "schema_object_embedding"])
        let missed = try store.read { db in
            let tables = try String.fetchAll(db, sql: """
                SELECT DISTINCT tables.name FROM sqlite_master AS tables, pragma_table_info(tables.name) AS columns
                WHERE tables.type = 'table' AND columns.name LIKE '%profileID'
                """)
            #expect(tables.count > handled.count)
            return try tables.filter { table in
                guard !handled.contains(table) else { return false }
                let keys = try Row.fetchAll(db, sql: "SELECT * FROM pragma_foreign_key_list(?)", arguments: [table])
                return !keys.contains { key in
                    let parent: String = key["table"], action: String = key["on_delete"]
                    return parent == "connection_profile" && action == "CASCADE"
                }
            }
        }
        #expect(missed.isEmpty)
    }
}
