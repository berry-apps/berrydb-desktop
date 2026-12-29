import Foundation
import GRDB

/// What the store keeps for one saved connection, counted for the question
/// before it is deleted.
public struct ConnectionContents: Equatable, Sendable {
    public var statements = 0
    public var results = 0
    public var plans = 0
    public var diagrams = 0
    public var schemaPoints = 0
    /// Names and descriptions of tables and columns, and what people answered
    /// about them.
    public var annotations = 0
    public var conversations = 0
    /// They stay when the connection goes.
    public var savedQueries = 0

    public init() {}

    static func + (one: ConnectionContents, other: ConnectionContents) -> ConnectionContents {
        var sum = one
        sum.statements += other.statements
        sum.results += other.results
        sum.plans += other.plans
        sum.diagrams += other.diagrams
        sum.schemaPoints += other.schemaPoints
        sum.annotations += other.annotations
        sum.conversations += other.conversations
        sum.savedQueries += other.savedQueries
        return sum
    }
}

/// What the store keeps for connections that are not in it.
public struct LeftoverRows: Equatable, Sendable {
    public let connections: Set<UUID>
    /// Of all of them together.
    public let contents: ConnectionContents
}

/// What SQLite says is wrong with the store.
public struct StoreDamage: Error, Equatable {
    public let report: String
}

extension BerryStore {
    /// The tables whose rows belong to the connection in `profileID` and that
    /// no foreign key ties to it. `artifact_version` and the conversations
    /// name it in another way, and `schemaTables` are apart because they can
    /// go while the connection stays.
    static let connectionTables = [
        "query_history", "schema_snapshot", "editor_session", "workspace_action", "ai_connection_setting",
        "recommendation_feedback", "query_replay", "daily_review", "runtime_metric", "artifact",
    ]

    /// Deletes a saved connection. The caller must also delete its secrets in
    /// the Keychain. The key must be the UUID itself: GRDB stores a UUID as a
    /// 16-byte blob, so a uuidString key would never match.
    ///
    /// Everything kept for the connection goes in the same transaction, except
    /// the saved queries: a person wrote and named them. They keep the ID of
    /// the connection, `savedQueries(profileID:)` offers them in every one,
    /// and their folder gets its name, so that the list says where they are
    /// from.
    ///
    /// The profile's MCP access rows go with it by cascade, without an MCP
    /// key rotation. A copy of those rows restored into the file, together
    /// with the profile row, could verify again; that is acceptable because
    /// the profile's secrets are deleted from the Keychain with it, so the
    /// helper has no credential to use for it, and a connection that needs
    /// none is one the same-user process can open without BerryDB.
    public func deleteProfile(id: UUID) throws {
        _ = try write { db in
            try Self.deleteRows(db, ofConnection: id)
            try Self.nameFolders(db, ofSavedQueriesOf: id)
            try ConnectionProfile.deleteOne(db, key: id)
        }
    }

    private static func nameFolders(_ db: Database, ofSavedQueriesOf id: UUID) throws {
        let stored = try String.fetchOne(db, sql: "SELECT name FROM connection_profile WHERE id = ?", arguments: [id])
        let name = (stored ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        try db.execute(sql: """
            UPDATE saved_query
            SET folder = CASE WHEN COALESCE(folder, '') = '' THEN :name ELSE folder || ' (' || :name || ')' END
            WHERE profileID = :id
            """, arguments: ["name": name, "id": id])
    }

    private static func deleteRows(_ db: Database, ofConnection id: UUID) throws {
        try deleteSchemaGraphRows(db, profileID: id)
        try deleteAIThreads(db, ids: threads(db, ofConnection: id))
        try db.execute(
            sql: "DELETE FROM artifact_version WHERE artifactID IN (SELECT id FROM artifact WHERE profileID = ?)", arguments: [id]
        )
        for table in connectionTables {
            try db.execute(sql: "DELETE FROM \(table) WHERE profileID = ?", arguments: [id])
        }
    }

    /// Deletes the threads and everything scoped to them: messages, their
    /// embeddings, a question that waits and a draft. No FK cascade (the
    /// embeddings live in a vec0 virtual table, which doesn't support foreign
    /// keys), so this deletes explicitly in dependency order.
    static func deleteAIThreads(_ db: Database, ids: [UUID]) throws {
        guard !ids.isEmpty else { return }
        let thread = Column("threadID")
        _ = try AIPendingInteractionRecord.filter(ids.contains(thread)).deleteAll(db)
        _ = try AIPendingReportDraftRecord.filter(ids.contains(thread)).deleteAll(db)
        // One pass over the vectors for all of them. The key is
        // "threadID#seq", and the ID has 36 characters.
        let marks = databaseQuestionMarks(count: ids.count)
        try db.execute(
            sql: "DELETE FROM ai_message_embedding WHERE substr(messageKey, 1, 36) IN (\(marks))",
            arguments: StatementArguments(ids.map(\.uuidString))
        )
        _ = try AIMessageRecord.filter(ids.contains(thread)).deleteAll(db)
        _ = try AIThreadRecord.deleteAll(db, keys: ids)
    }

    /// What is kept for the connection, by counts that read an index.
    public func contents(ofConnection id: UUID) throws -> ConnectionContents {
        try read { db in try Self.contents(db, ofConnection: id) }
    }

    private static func contents(_ db: Database, ofConnection id: UUID) throws -> ConnectionContents {
        func count(_ table: String) throws -> Int {
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table) WHERE profileID = ?", arguments: [id]) ?? 0
        }
        var contents = ConnectionContents()
        contents.statements = try count("query_history")
        contents.results = try count("artifact")
        contents.plans = try count("query_replay")
        contents.diagrams = try count("saved_diagram")
        contents.schemaPoints = try count("schema_point")
        contents.annotations = try count("schema_annotation")
        contents.savedQueries = try count("saved_query")
        contents.conversations = try threads(db, ofConnection: id).count
        return contents
    }

    // MARK: Rows of connections that are gone

    /// What is kept for connections that are not in the store, such as the
    /// row of a statement that ended after its connection was deleted. Nil
    /// when there is nothing, and when the store has no connection at all: a
    /// store that lost its connections would otherwise look like one whose
    /// connections were all deleted.
    ///
    /// Such a row names a connection: `profileID`, or the first part of a
    /// conversation's `connectionKey`, is an ID that no connection has. What
    /// never belonged to a saved one, as after opening a file without saving
    /// it, has NULL there and does not count, and neither does a key that is
    /// no ID. Saved queries do not count: they stay.
    public func leftoverRows() throws -> LeftoverRows? {
        try read { db in
            let missing = try Self.missingConnections(db)
            guard !missing.isEmpty else { return nil }
            var contents = ConnectionContents()
            for id in missing {
                let kept = try Self.contents(db, ofConnection: id)
                contents = contents + kept
            }
            return LeftoverRows(connections: missing, contents: contents)
        }
    }

    /// Deletes the rows of `connections`, as `leftoverRows` found them. A
    /// connection that is in the store by now keeps its rows. Each one is a
    /// transaction of its own, so that no other write waits for all of them.
    ///
    /// Throws `StoreDamage` and deletes nothing when SQLite finds a problem in
    /// the file: a connection may then be missing without having been deleted
    /// (https://www.sqlite.org/pragma.html#pragma_quick_check).
    public func deleteLeftoverRows(of connections: Set<UUID>) throws {
        let report = try read { db in try String.fetchOne(db, sql: "PRAGMA quick_check(1)") }
        guard report == "ok" else { throw StoreDamage(report: report ?? "") }
        for id in connections {
            try write { db in
                let saved = try UUID.fetchSet(db, sql: "SELECT id FROM connection_profile")
                guard !saved.isEmpty, !saved.contains(id) else { return }
                try Self.deleteRows(db, ofConnection: id)
            }
        }
    }

    private static func missingConnections(_ db: Database) throws -> Set<UUID> {
        let saved = try UUID.fetchSet(db, sql: "SELECT id FROM connection_profile")
        guard !saved.isEmpty else { return [] }
        var named = Set(try threadConnections(db).map(\.connection))
        for table in connectionTables + ["schema_graph_state"] {
            // Each step looks up the next ID in the index on `profileID`, so
            // the cost follows the number of connections, not of rows
            // (https://www.sqlite.org/lang_with.html).
            let ids = try DatabaseValue.fetchAll(db, sql: """
                WITH RECURSIVE named(id) AS (
                    SELECT MIN(profileID) FROM \(table)
                    UNION ALL
                    SELECT (SELECT MIN(profileID) FROM \(table) WHERE profileID > named.id) FROM named WHERE named.id IS NOT NULL
                )
                SELECT id FROM named WHERE id IS NOT NULL
                """)
            named.formUnion(ids.compactMap { UUID.fromDatabaseValue($0) })
        }
        return named.subtracting(saved)
    }

    private static func threads(_ db: Database, ofConnection id: UUID) throws -> [UUID] {
        try threadConnections(db).filter { $0.connection == id }.map(\.thread)
    }

    /// The key of a conversation is the ID of its connection, with
    /// "/database" behind it for another database of the server.
    private static func threadConnections(_ db: Database) throws -> [(thread: UUID, connection: UUID)] {
        let rows = try Row.fetchAll(db, sql: "SELECT id, connectionKey FROM ai_thread WHERE connectionKey IS NOT NULL")
        return rows.compactMap { row in
            let key: String = row["connectionKey"]
            let parts = key.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            guard let first = parts.first, let connection = UUID(uuidString: String(first)) else { return nil }
            let thread: UUID = row["id"]
            return (thread: thread, connection: connection)
        }
    }
}
