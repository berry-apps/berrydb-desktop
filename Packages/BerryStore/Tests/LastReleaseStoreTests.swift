import BerryDriverKit
import CryptoKit
import Foundation
import GRDB
import Testing

@testable import BerryStore

/// The store of a person with version 1.4.0: a sealed connection, one that was
/// never sealed, and something of everything that is made with them. No text
/// holds a password.
struct LastReleaseStore {
    static let version = "v247-connection-names"
    private static let day = Date(timeIntervalSince1970: 1_790_000_000)

    /// The columns of each table.
    typealias Tables = [String: [String]]
    /// The rows of each table. Each row differs from the others by its key.
    typealias Contents = [String: Set<[DatabaseValue]>]

    let key = SymmetricKey(size: .bits256)
    let shop: ConnectionProfile
    private let file: ConnectionProfile
    private let tab, plan: UUID
    private let artifact, thread, diagram, comparison, project: UUID
    private let statement = "SELECT password FROM users WHERE note = 'kept'"
    private let content = Data(#"{"tables":["orders"]}"#.utf8)

    init() {
        (tab, plan, artifact, thread) = (UUID(), UUID(), UUID(), UUID())
        (diagram, comparison, project) = (UUID(), UUID(), UUID())
        var shop = ConnectionProfile(
            driverID: "postgres", name: "Shop", groupName: "Team", host: "db.example", port: 5432, username: "app", database: "shop",
            tlsMode: "verifyFull", sshEnabled: true, sshHost: "bastion.example", sshPort: 22, sshUsername: "ops",
            sshJumpHosts: [SSHJumpHostProfile(host: "jump.example", username: "ops")], createdAt: Self.day
        )
        shop.environment = .staging
        shop.writeConfirmation = WriteConfirmation.destructive.rawValue
        self.shop = shop
        file = ConnectionProfile(driverID: "sqlite", name: "Notes", sortOrder: 1, filePath: "/data/notes.db", createdAt: Self.day)
    }

    // MARK: Writing

    /// Writes the file at `path`, with a row in each table, and leaves it in
    /// WAL mode as the app does.
    func write(to path: String) throws -> (tables: Tables, contents: Contents) {
        let pool = try DatabasePool(path: path, configuration: BerryStoreMigrationRecoveryTests.configuration)
        try BerryStore.migrator.migrate(pool, upTo: Self.version)
        let written: (tables: Tables, contents: Contents) = try pool.write { db in
            try db.execute(sql: "DELETE FROM store_maintenance")
            let tables = try Self.tables(db)
            try insert(into: tables, db)
            for table in tables.keys.sorted() where !Self.isPartOfVectors(table) {
                let isEmpty = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \"\(table)\"") == 0
                if isEmpty { try fill(table, db) }
            }
            return (tables, try Self.contents(of: tables, db))
        }
        try pool.close()
        return written
    }

    /// What the person made, with no more than the columns in `tables`.
    func insert(into tables: Tables, _ db: Database) throws {
        let source = try made()
        // Until the end of the transaction, so that the order does not matter.
        try db.execute(sql: "PRAGMA defer_foreign_keys = ON")
        for (table, columns) in tables where !Self.isPartOfVectors(table) {
            let marks = Array(repeating: "?", count: columns.count).joined(separator: ", ")
            for row in try source.fetchForTesting("SELECT \(Self.list(columns)) FROM \"\(table)\"") {
                try db.execute(
                    sql: "INSERT INTO \"\(table)\" (\(Self.list(columns))) VALUES (\(marks))",
                    arguments: StatementArguments(Array(row.databaseValues))
                )
            }
        }
        let vector = Data(repeating: 1, count: BerryStore.aiMessageEmbeddingDimension * MemoryLayout<Float>.size)
        try db.execute(
            sql: "INSERT INTO ai_message_embedding (messageKey, embedding) VALUES (?, ?)", arguments: ["\(thread.uuidString)#0", vector]
        )
        try db.execute(
            sql: "INSERT INTO schema_object_embedding (objectKey, profileID, embedding) VALUES (?, ?, ?)",
            arguments: ["\(shop.id.uuidString)#orders", shop.id.uuidString, vector]
        )
    }

    private func made() throws -> BerryStore {
        let store = try BerryStore(path: ":memory:"), day = Self.day
        try store.save(shop, key: key)
        try store.save(file)
        try store.saveMCPProject(
            MCPProject(id: project, name: "Agents", isEnabled: true, profiles: [MCPProfileAccess(profileID: shop.id, liveRead: true)]),
            sealingKey: key, previousKey: nil
        )
        try store.saveAISetting(assistant)
        try store.saveEditorSession(EditorSessionRecord(
            id: tab, profileID: shop.id, title: "SQL 1", text: statement, updatedAt: day, rowLimit: 500, databaseName: "shop"
        ))
        try store.record(QueryHistoryEntry(
            profileID: shop.id, sql: statement, startedAt: day, durationMS: 7, status: "failed", errorMessage: "canceled near 'kept'",
            databaseName: "shop", transactionState: .undone, settledAt: day
        ))
        try store.saveSavedQuery(
            SavedQuery(profileID: shop.id, name: "Users", sql: statement, folder: "Team", createdAt: day, updatedAt: day)
        )
        for (id, note) in [(plan, "kept"), (UUID(), nil)] as [(UUID, String?)] {
            try store.saveQueryReplaySnapshot(QueryReplaySnapshotRecord(
                id: id, profileID: shop.id, queryHash: QueryReplayRecord.hash(of: statement), sql: statement, ts: day, durationMS: 1.5,
                planJSON: "{}", planKind: .estimated, databaseName: "shop", isDatabaseKnown: true, keptPlan: "{}", note: note,
                isPlanOnly: true
            ))
        }
        try store.saveArtifact(Artifact(id: artifact, profileID: shop.id, kind: .editorTab, title: "Users", createdAt: day, updatedAt: day))
        try store.appendArtifactVersion(artifactID: artifact, payload: "SELECT 1", resultSnapshotJSON: nil)
        try store.appendArtifactVersion(artifactID: artifact, payload: statement, resultSnapshotJSON: #"{"rows":  [["1"]]}"#)
        try store.saveAIThread(AIThreadRecord(
            id: thread, dialect: "postgres", connectionKey: shop.id.uuidString, title: "Users", createdAt: day, updatedAt: day
        ))
        try store.appendAIMessage(AIMessageRecord(threadID: thread, seq: 0, role: "user", content: "Which users?", createdAt: day))
        try store.appendAIMessage(AIMessageRecord(threadID: thread, seq: 1, role: "assistant", content: statement, createdAt: day))
        try store.addDiagram(
            SavedDiagram(id: diagram, profileID: shop.id, name: "Orders", database: "shop", content: content, updatedAt: day)
        )
        try store.save(SavedSchemaComparison(
            id: comparison, name: "Shop and notes", sourceProfileID: shop.id, targetProfileID: file.id, settingsJSON: "{}", updatedAt: day
        ))
        try store.recordRecommendationFeedback(
            RecommendationFeedbackRecord(profileID: shop.id, insightID: "unused-index:orders", action: .dismissed, ts: day)
        )
        return store
    }

    private var assistant: AIConnectionSetting {
        AIConnectionSetting(
            profileID: shop.id, aiEnabled: true, allowSampleRows: true, autoApproveSelects: false, consentGiven: true, updatedAt: Self.day
        )
    }

    /// Inserts a row with a value in each column. A key of 16 bytes is that of
    /// the connection everywhere, so that each reference leads to a row.
    private func fill(_ table: String, _ db: Database) throws {
        let columns = try db.columns(in: table)
        let values = columns.map { column -> DatabaseValue in
            switch column.type.uppercased() {
            case "BLOB": return shop.id.databaseValue
            case "INTEGER", "BOOLEAN": return 1.databaseValue
            case "DOUBLE": return 1.5.databaseValue
            case "DATETIME": return Self.day.databaseValue
            default: return "\(table).\(column.name)".databaseValue
            }
        }
        let marks = Array(repeating: "?", count: columns.count).joined(separator: ", ")
        try db.execute(
            sql: "INSERT INTO \"\(table)\" (\(Self.list(columns.map(\.name)))) VALUES (\(marks))", arguments: StatementArguments(values)
        )
    }

    // MARK: Reading

    /// Every table but the virtual ones, whose rows are in the tables behind
    /// them.
    static func tables(_ db: Database) throws -> Tables {
        let names = try String.fetchAll(db, sql: """
            SELECT name FROM sqlite_master WHERE type = 'table' AND sql NOT LIKE 'CREATE VIRTUAL TABLE%'
                AND name NOT LIKE 'sqlite!_%' ESCAPE '!' AND name <> 'grdb_migrations'
            """)
        return try Dictionary(uniqueKeysWithValues: names.map { name -> (String, [String]) in
            (name, try db.columns(in: name).map(\.name))
        })
    }

    static func contents(of tables: Tables, _ db: Database) throws -> Contents {
        try Dictionary(uniqueKeysWithValues: tables.map { table, columns -> (String, Set<[DatabaseValue]>) in
            let rows = try Row.fetchAll(db, sql: "SELECT \(list(columns)) FROM \"\(table)\"")
            return (table, Set(rows.map { Array($0.databaseValues) }))
        })
    }

    private static func isPartOfVectors(_ table: String) -> Bool { table.contains("_embedding_") }
    private static func list(_ columns: [String]) -> String { columns.map { "\"\($0)\"" }.joined(separator: ", ") }

    /// Reads what the person made as the app does.
    func expectEverything(in store: BerryStore) throws {
        let connection = try #require(try store.sealedConnection(id: shop.id, key: key))
        #expect(connection.isConfirmed && connection.profile == shop)
        let unsealed = try #require(try store.sealedConnection(id: file.id, key: key))
        #expect(!unsealed.isConfirmed && !unsealed.wasChanged && unsealed.stored == file)
        #expect(try store.aiSetting(profileID: shop.id) == assistant)
        let agents = try #require(try store.verifiedMCPProject(id: project, key: key))
        #expect(agents.projectTagValid && agents.liveReadProfileIDs == [shop.id])

        let tabs = try store.editorSessions(profileID: shop.id)
        #expect(tabs.map(\.id) == [tab] && tabs.map(\.text) == [statement] && tabs.map(\.rowLimit) == [500])
        let history = try store.history(for: .profile(shop.id))
        #expect(history.map(\.sql) == [statement] && history.map(\.errorMessage) == ["canceled near 'kept'"])
        #expect(try store.savedQueries(profileID: shop.id).filter { $0.profileID == shop.id }.map(\.sql) == [statement])
        let plans = try store.savedPlans(of: (shop.id, QueryReplayRecord.hash(of: statement)))
        #expect(plans.count == 2 && plans.first(where: { $0.id == plan })?.note == "kept")
        #expect(try store.keptPlan(id: plan) == "{}")

        #expect(try store.artifacts(profileID: shop.id).map(\.id) == [artifact])
        let versions = try store.artifactVersions(artifactID: artifact)
        #expect(versions.map(\.payload) == ["SELECT 1", statement])
        #expect(versions.map(\.resultSnapshotJSON) == [nil, #"{"rows":  [["1"]]}"#])
        #expect(try store.aiThreads(connectionKey: shop.id.uuidString).map(\.id) == [thread])
        let messages = try store.aiMessages(threadID: thread)
        #expect(messages.map(\.content) == ["Which users?", statement])
        // Which statements an answer had was not written down.
        #expect(messages.map(\.readsJSON) == [nil, nil])

        #expect(try store.savedDiagram(id: diagram)?.content == content)
        let comparisons = try store.savedSchemaComparisons().filter { $0.id == comparison }
        #expect(comparisons.map(\.sourceProfileID) == [shop.id] && comparisons.map(\.targetProfileID) == [file.id])
        #expect(try store.dismissedInsightIDs(profileID: shop.id) == ["unused-index:orders"])
    }
}

@Suite("A store of version 1.4.0")
struct LastReleaseStoreTests {
    private func temporaryStore() -> (path: String, remove: () -> Void) {
        let recovery = BerryStoreMigrationRecoveryTests(), path = recovery.tempPath()
        return (path, { recovery.removeStore(at: path) })
    }

    private func expect(_ contents: LastReleaseStore.Contents, of tables: LastReleaseStore.Tables, in store: BerryStore) throws {
        let now = try store.read { try LastReleaseStore.contents(of: tables, $0) }
        for (table, rows) in contents { #expect(now[table] == rows, "\(table)") }
    }

    /// The rows of all tables stay as they were, by every column they had.
    @Test func openingItKeepsEverything() throws {
        let (path, remove) = temporaryStore()
        defer { remove() }
        let release = LastReleaseStore()
        let (tables, contents) = try release.write(to: path)
        #expect(tables.count > 30 && !contents.values.contains([]))

        let store = try BerryStore(path: path)

        try expect(contents, of: tables, in: store)
        try release.expectEverything(in: store)
        #expect(try store.read { try String.fetchAll($0, sql: "PRAGMA integrity_check") } == ["ok"])
        let applied = try store.read { try String.fetchSet($0, sql: "SELECT identifier FROM grdb_migrations") }
        #expect(applied == Set(BerryStore.migrator.migrations))
    }

    /// Version 1.4.0 can write into an upgraded store, with the columns it
    /// knows. What it wrote is there at the next opening, beside the rest.
    @Test func whatItWritesAfterTheUpgradeIsKept() throws {
        let (path, remove) = temporaryStore()
        defer { remove() }
        let first = LastReleaseStore(), later = LastReleaseStore()
        let (tables, _) = try first.write(to: path)
        _ = try BerryStore(path: path)

        let pool = try DatabasePool(path: path, configuration: BerryStoreMigrationRecoveryTests.configuration)
        let contents: LastReleaseStore.Contents = try pool.write { db in
            try later.insert(into: tables, db)
            // It orders a rewrite of the file by this name.
            try db.execute(sql: "INSERT OR IGNORE INTO store_maintenance (task) VALUES ('erase-masked-passwords')")
            return try LastReleaseStore.contents(of: tables, db)
        }
        try pool.close()

        let store = try BerryStore(path: path)

        try expect(contents, of: tables, in: store)
        for release in [first, later] { try release.expectEverything(in: store) }
        let order = "SELECT tries, notBefore FROM store_maintenance WHERE task = 'erase-masked-passwords'"
        let orders = try store.fetchForTesting(order)
        #expect(orders.map { $0["tries"] as Int } == [0] && orders.map { $0["notBefore"] as Date? } == [nil])
        store.eraseDeletedContent()
        #expect(try store.fetchForTesting(order).isEmpty)
        try expect(contents.filter { $0.key != "store_maintenance" }, of: tables, in: store)
    }
}
