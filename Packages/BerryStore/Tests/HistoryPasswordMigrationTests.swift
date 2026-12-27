import Foundation
import GRDB
import Testing

@testable import BerryStore

@Suite("Passwords in recorded history")
struct BerryStoreMigrationTests {
    private static let mask = "••••••"
    private static let before = "v39-ssh-jump-hosts"

    private func configuration() -> Configuration {
        var configuration = Configuration()
        configuration.prepareDatabase { db in try SQLiteVecExtension.install(into: db) }
        return configuration
    }

    /// A store as the build before the migration left it, with one connection
    /// per engine.
    private func queueBeforeMigration(path: String = ":memory:") throws -> (DatabaseQueue, [String: UUID]) {
        let queue = try DatabaseQueue(path: path, configuration: configuration())
        try BerryStore.migrator.migrate(queue, upTo: Self.before)
        var profiles: [String: UUID] = [:]
        try queue.write { db in
            for driver in ["postgres", "mysql", "sqlserver", "sqlite", "mongodb"] {
                let id = UUID()
                profiles[driver] = id
                // Written as SQL: the record of today names columns that
                // later migrations add.
                try db.execute(
                    sql: """
                        INSERT INTO connection_profile
                            (id, driverID, name, sortOrder, tlsMode, elasticsearchAPIKeyEnabled, sshEnabled,
                             historyEnabled, createdAt)
                        VALUES (?, ?, ?, 0, 'prefer', 0, 0, 1, ?)
                        """,
                    arguments: [id, driver, driver, Date()]
                )
            }
        }
        return (queue, profiles)
    }

    private func entry(_ sql: String, _ profile: UUID?, error: String? = nil) -> QueryHistoryEntry {
        QueryHistoryEntry(
            profileID: profile, sql: sql, startedAt: Date(timeIntervalSince1970: 1_000), durationMS: 7,
            status: error == nil ? "success" : "failed", rowCount: 3, errorMessage: error
        )
    }

    /// Written as SQL for the same reason as the profiles.
    private func insert(_ entry: QueryHistoryEntry, into db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO query_history (id, profileID, sql, startedAt, durationMS, status, rowCount, errorMessage)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                entry.id, entry.profileID, entry.sql, entry.startedAt, entry.durationMS, entry.status, entry.rowCount,
                entry.errorMessage,
            ]
        )
    }

    /// Written as SQL for the same reason as the profiles.
    private func insert(_ snapshot: QueryReplaySnapshotRecord, into db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO query_replay (id, profileID, queryHash, sql, ts, durationMS, planJSON)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                snapshot.id, snapshot.profileID, snapshot.queryHash, snapshot.sql, snapshot.ts, snapshot.durationMS,
                snapshot.planJSON,
            ]
        )
    }

    private func rows(_ queue: DatabaseQueue, _ table: String) throws -> [Row] {
        try queue.read { try Row.fetchAll($0, sql: "SELECT rowid, * FROM \(table) ORDER BY rowid") }
    }

    /// Every statement and message, before and after, with its engine. A nil
    /// engine is a connection deleted since.
    @Test func redactHistorySecretsMigration() throws {
        let mask = Self.mask
        let cases: [(driver: String?, sql: String, error: String?, keptSQL: String, keptError: String?)] = [
            ("postgres", #"CREATE ROLE "app" WITH LOGIN PASSWORD 'hunter2'"#, nil,
             #"CREATE ROLE "app" WITH LOGIN PASSWORD '\#(mask)'"#, nil),
            ("mysql", "CREATE USER `app`@`%` IDENTIFIED BY 'hunter2'", "Operation CREATE USER failed for 'app'@'%'",
             "CREATE USER `app`@`%` IDENTIFIED BY '\(mask)'", "Operation CREATE USER failed for 'app'@'%'"),
            ("sqlserver", "CREATE LOGIN [app] WITH PASSWORD = N'hunter2'", "Incorrect syntax near 'hunter2'.",
             "CREATE LOGIN [app] WITH PASSWORD = N'\(mask)'", "Incorrect syntax near '\(mask)'."),
            ("postgres", #"ALTER ROLE "app" WITH PASSWORD 'o''brien'"#, nil, #"ALTER ROLE "app" WITH PASSWORD '\#(mask)'"#, nil),
            ("mysql", "alter user app identified with sha256_password by \"hunter2\" require ssl", nil,
             "alter user app identified with sha256_password by \"\(mask)\" require ssl", nil),
            ("sqlserver", "ALTER LOGIN [app] WITH PASSWORD = 'new' OLD_PASSWORD = 'old'", nil,
             "ALTER LOGIN [app] WITH PASSWORD = '\(mask)' OLD_PASSWORD = '\(mask)'", nil),
            ("mysql", "SET PASSWORD FOR 'app'@'%' = 'new' REPLACE 'old'", nil,
             "SET PASSWORD FOR 'app'@'%' = '\(mask)' REPLACE '\(mask)'", nil),
            ("postgres", "DO $$ BEGIN CREATE ROLE app PASSWORD 'hunter2'; END $$", nil,
             "DO $$ BEGIN CREATE ROLE app PASSWORD '\(mask)'; END $$", nil),
            ("postgres", "CREATE FUNCTION f() RETURNS void LANGUAGE plpgsql AS "
                + "$f$ BEGIN EXECUTE $q$ALTER ROLE a PASSWORD 'hunter2'$q$; END $f$", nil,
             "CREATE FUNCTION f() RETURNS void LANGUAGE plpgsql AS "
                + "$f$ BEGIN EXECUTE $q$ALTER ROLE a PASSWORD '\(mask)'$q$; END $f$", nil),
            ("sqlserver", "CREATE LOGIN a WITH PASSWORD = 0x0200AB HASHED", nil,
             "CREATE LOGIN a WITH PASSWORD = \(mask) HASHED", nil),
            // The rest of a script stays.
            ("mysql", "USE shop; CREATE USER a IDENTIFIED BY 'hunter2'; SELECT * FROM t WHERE password = 'x'", nil,
             "USE shop; CREATE USER a IDENTIFIED BY '\(mask)'; SELECT * FROM t WHERE password = 'x'", nil),
            // A backslash before a quote, read as each sql_mode reads it.
            ("mysql", #"CREATE USER a IDENTIFIED BY 'it\'s' PASSWORD EXPIRE"#, nil,
             "CREATE USER a IDENTIFIED BY '\(mask)' PASSWORD EXPIRE", nil),
            ("mysql", #"CREATE USER a IDENTIFIED BY 'end\'"#, nil, "CREATE USER a IDENTIFIED BY '\(mask)'", nil),
            ("mysql", #"CREATE USER a IDENTIFIED BY 'a\''b'"#, nil, "CREATE USER a IDENTIFIED BY '\(mask)'", nil),
            (nil, #"CREATE USER a IDENTIFIED BY 'it\'s'"#, nil, "CREATE USER a IDENTIFIED BY '\(mask)'", nil),
            // An unclosed quote leaves the end of the password unknown.
            ("mysql", "CREATE USER a IDENTIFIED BY 'it's hunter2'", "use near 's hunter2'' at line 1",
             "CREATE USER a IDENTIFIED BY '\(mask)", "use near '\(mask)'"),
            ("mysql", "CREATE USER o'brien IDENTIFIED BY 'hunter2'", nil,
             "CREATE USER o'brien IDENTIFIED BY '\(mask)", nil),
            // The server ended the literal earlier than the statement reads,
            // so its excerpt starts inside the password.
            ("postgres", #"CREATE ROLE a PASSWORD 'it\'hunter2'"#, #"syntax error at or near "hunter2""#,
             "CREATE ROLE a PASSWORD '\(mask)'", "syntax error at or near '\(mask)'"),
            ("postgres", "CREATE ROLE a PASSWORD 'x' $$hunter2$$", #"syntax error at or near "$$hunter2$$""#,
             "CREATE ROLE a PASSWORD '\(mask)' $$\(mask)$$", #"syntax error at or near "$$\#(mask)$$""#),
            // The excerpt stops inside the password.
            ("mysql", "CREATE USER a X IDENTIFIED BY 'hunter2'", "near 'X IDENTIFIED BY 'hun' at line 1",
             "CREATE USER a X IDENTIFIED BY '\(mask)'", "near 'X IDENTIFIED BY '\(mask)' at line 1"),
        ]
        let (queue, profiles) = try queueBeforeMigration()
        try queue.write { db in
            for item in cases {
                try insert(entry(item.sql, item.driver.map { profiles[$0]! } ?? UUID(), error: item.error), into: db)
            }
        }
        let original = try rows(queue, "query_history")

        try BerryStore.migrator.migrate(queue)

        let migrated = try rows(queue, "query_history")
        #expect(migrated.count == cases.count)
        for (index, item) in cases.enumerated() {
            #expect(migrated[index]["sql"] as String == item.keptSQL)
            #expect(migrated[index]["errorMessage"] as String? == item.keptError)
            for column in original[index].columnNames where column != "sql" && column != "errorMessage" {
                #expect(
                    migrated[index][column] as DatabaseValue == original[index][column] as DatabaseValue,
                    "\(column) of \(item.sql)"
                )
            }
        }
    }

    /// Statements and requests that only look like an account change, each
    /// recorded with an error that quotes it: no column of any row changes.
    static let lookalikes: [(driver: String, sql: String)] = [
        ("postgres", "SELECT * FROM users WHERE password = 'hunter2'"),
        ("postgres", "UPDATE users SET password = 'hunter2' WHERE id = 1"),
        ("mysql", "INSERT INTO users (name, password) VALUES ('ann', 'hunter2')"),
        ("mysql", "REPLACE user SET password = 'hunter2'"),
        ("mysql", "SELECT PASSWORD('hunter2')"),
        ("mysql", "INSERT INTO help VALUES ('CREATE USER a IDENTIFIED BY ''hunter2''')"),
        ("mysql", #"INSERT INTO help VALUES ('CREATE USER a IDENTIFIED BY \'hunter2\'')"#),
        ("postgres", "INSERT INTO help VALUES ($$CREATE ROLE a PASSWORD 'hunter2'$$)"),
        ("postgres", "SELECT $q$ALTER ROLE a PASSWORD 'hunter2'$q$ AS password"),
        ("postgres", "SELECT 1 -- CREATE ROLE a PASSWORD 'hunter2'"),
        ("postgres", "/* ALTER ROLE a PASSWORD 'hunter2' */ SELECT 1"),
        ("mysql", "SELECT 1 # CREATE USER a IDENTIFIED BY 'hunter2'"),
        ("mysql", "ALTER USER a PASSWORD EXPIRE INTERVAL 90 DAY COMMENT 'rotates'"),
        ("postgres", "ALTER ROLE a PASSWORD NULL VALID UNTIL '2030-01-01'"),
        ("mysql", "CREATE USER a IDENTIFIED BY ''"),
        ("postgres", "CREATE TABLE \"user\" (password text DEFAULT 'none', role text DEFAULT 'guest')"),
        ("mysql", "CREATE TABLE login (password varchar(80) COMMENT 'hashed')"),
        ("postgres", "SELECT identified, 'x' FROM birds GROUP BY 'x'"),
        ("postgres", "ALTER ROLE a SET password_encryption = 'scram-sha-256'"),
        ("mysql", "GRANT SELECT (password) ON shop.users TO 'ann'@'%'"),
        ("sqlserver", "SELECT [create user], [password] FROM t WHERE note = 'it''s'"),
        ("sqlite", "SELECT 'password' AS \"identified by\""),
        ("mysql", "SELECT password FROM t WHERE note = 'it's"),
        ("mongodb", #"db.users.find({password: "hunter2"})"#),
        ("mongodb", #"{"query":{"match":{"password":"hunter2","role":"create user"}}}"#),
        ("mysql", "CREATE USER a IDENTIFIED BY '••••••'"),
    ]

    @Test func leavesEveryOtherRowExactlyAsItWas() throws {
        let (queue, profiles) = try queueBeforeMigration()
        try queue.write { db in
            for (driver, sql) in Self.lookalikes {
                for profile in [profiles[driver], nil, UUID()] {
                    try insert(entry(sql, profile, error: "syntax error near 'hunter2' in \(sql)"), into: db)
                }
                try insert(QueryReplaySnapshotRecord(
                    profileID: profiles[driver]!, queryHash: QueryReplayRecord.hash(of: sql), sql: sql,
                    ts: Date(timeIntervalSince1970: 1_000), durationMS: 1.5, planJSON: "{}"
                ), into: db)
            }
        }
        let history = try rows(queue, "query_history")
        let replays = try rows(queue, "query_replay")
        let profileRows = try rows(queue, "connection_profile")

        // Later migrations add columns to these tables.
        try BerryStore.migrator.migrate(queue, upTo: "v40-mask-history-passwords")

        for (row, original) in zip(try rows(queue, "query_history"), history) {
            #expect(row == original, "\(original["sql"] as String) of \(original["profileID"] as DatabaseValue)")
        }
        #expect(try rows(queue, "query_replay") == replays)
        #expect(try rows(queue, "connection_profile") == profileRows)
    }

    /// History holds statements cut anywhere, and a trap in the migration
    /// would keep the store from opening.
    @Test func readsEveryPrefixOfAStatement() {
        let statements = Self.lookalikes.map(\.sql) + [
            #"CREATE ROLE a PASSWORD E'h\'x' 'y' VALID UNTIL 'z'"#,
            "DO $a$ BEGIN EXECUTE $q$ALTER ROLE a PASSWORD 'x'$q$; END $a$",
            "ALTER ROLE a PASSWORD $p$x$p$ $$y$$; SELECT 1",
            "ALTER LOGIN [a]]b] WITH PASSWORD = N'o''x' OLD_PASSWORD = 'y' /* c /* d */ */",
            "SET PASSWORD FOR 'a'@'%' = PASSWORD('x') REPLACE \"y\" -- d",
            "CREATE USER a IDENTIFIED WITH `p` BY _utf8mb4'mật khẩu', b IDENTIFIED BY U&\"x\"",
            "CREATE LOGIN a WITH PASSWORD = 0x02AB HASHED",
        ]
        for statement in statements {
            for length in 0...statement.count {
                let sql = String(statement.prefix(length))
                for driver in ["postgres", "mysql", "sqlserver", "sqlite", nil] {
                    let found = HistoryPasswordMigration.passwords(in: sql, driver: driver)
                    #expect(HistoryPasswordMigration.masked(sql, found).hasPrefix(String(sql.prefix(3))))
                    _ = HistoryPasswordMigration.masked(message: "error near '\(sql.suffix(9))'", sql: sql, found)
                }
            }
        }
    }

    /// The hash groups the snapshots of one statement. It is computed from
    /// the text, so it follows the masked text, and a snapshot saved later
    /// joins the group.
    @Test func redactsQueryReplay() throws {
        let (queue, profiles) = try queueBeforeMigration()
        let profile = try #require(profiles["mysql"])
        let sql = "CREATE USER a  IDENTIFIED BY 'hunter2'"
        let snapshot = QueryReplaySnapshotRecord(
            profileID: profile, queryHash: QueryReplayRecord.hash(of: sql), sql: sql,
            ts: Date(timeIntervalSince1970: 1_000), durationMS: 1.5, planJSON: "{}"
        )
        try queue.write { try insert(snapshot, into: $0) }

        try BerryStore.migrator.migrate(queue)

        var expected = snapshot
        expected.sql = "CREATE USER a  IDENTIFIED BY '\(Self.mask)'"
        expected.queryHash = QueryReplayRecord.hash(of: expected.sql)
        #expect(try queue.read { try QueryReplaySnapshotRecord.fetchAll($0) } == [expected])
    }

    // MARK: The store file

    private func temporaryStore() -> (path: String, remove: () -> Void) {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite").path
        return (path, {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        })
    }

    private func fileContains(_ text: String, at path: String) throws -> Bool {
        for suffix in ["", "-wal"] {
            guard let data = FileManager.default.contents(atPath: path + suffix) else { continue }
            if data.range(of: Data(text.utf8)) != nil { return true }
        }
        return false
    }

    private func freePages(at path: String) throws -> Int {
        try DatabaseQueue(path: path, configuration: configuration()).read {
            try Int.fetchOne($0, sql: "PRAGMA freelist_count") ?? 0
        }
    }

    private func pendingTasks(at path: String) throws -> [String] {
        try DatabaseQueue(path: path, configuration: configuration()).read {
            try String.fetchAll($0, sql: "SELECT task FROM store_maintenance")
        }
    }

    /// Fills pages and frees them again.
    private func leaveFreePages(at path: String) throws {
        let queue = try DatabaseQueue(path: path, configuration: configuration())
        try queue.write { db in
            let filler = String(repeating: "x", count: 2_000)
            for index in 0..<200 { try insert(entry("SELECT \(index) /*\(filler)*/", nil), into: db) }
        }
        try queue.write { try $0.execute(sql: "DELETE FROM query_history WHERE sql LIKE 'SELECT %'") }
    }

    @Test func vacuumRunsOnceAfterRedaction() throws {
        let (path, remove) = temporaryStore()
        defer { remove() }
        do {
            let (queue, profiles) = try queueBeforeMigration(path: path)
            try queue.write { db in
                try db.execute(sql: "PRAGMA secure_delete = OFF")
                try insert(entry("CREATE USER a IDENTIFIED BY 'hunter2-kept'", profiles["mysql"]), into: db)
                try insert(entry("CREATE USER b IDENTIFIED BY 'hunter2-deleted'", profiles["mysql"]), into: db)
            }
            try queue.write { try $0.execute(sql: "DELETE FROM query_history WHERE sql LIKE '%deleted%'") }
            try queue.close()
        }
        try leaveFreePages(at: path)
        #expect(try fileContains("hunter2-kept", at: path))
        #expect(try freePages(at: path) > 0)

        do {
            let store = try BerryStore(path: path)
            #expect(try store.history(for: .all).map(\.sql) == ["CREATE USER a IDENTIFIED BY '\(Self.mask)'"])
            #expect(try !fileContains("hunter2", at: path))
        }
        #expect(try freePages(at: path) == 0)
        #expect(try pendingTasks(at: path).isEmpty)

        try leaveFreePages(at: path)
        let left = try freePages(at: path)
        BerryStore.openedPaths.withLock { _ = $0.remove(path) }
        _ = try BerryStore(path: path)
        #expect(left > 0)
        #expect(try freePages(at: path) == left)
    }

    /// The versions of artifacts and the statements in their results, with the
    /// rewrite of the file that follows. A version without a password stays
    /// byte for byte.
    @Test func masksTheVersionsOfArtifacts() throws {
        let (path, remove) = temporaryStore()
        defer { remove() }
        let artifact = UUID(), plain = #"{"rows":[["password"]],  "columns":["a"]}"#
        let versions: [(payload: String, result: String?)] = [
            ("SELECT 1; CREATE USER a IDENTIFIED BY 'hunter2'",
             #"{"statements":[{"sql":"SELECT 1","rows":[["1"]]},"#
                + #"{"sql":"CREATE USER a IDENTIFIED BY 'hunter2'","error":"syntax error near 'hunter2'"}]}"#),
            ("ALTER USER a IDENTIFIED BY 'hunter2'", nil),
            ("SELECT * FROM t WHERE password = 'kept'", plain),
        ]
        do {
            let (queue, profiles) = try queueBeforeMigration(path: path)
            try BerryStore.migrator.migrate(queue, upTo: "v244-known-server")
            try queue.write { db in
                try db.execute(sql: "PRAGMA secure_delete = OFF")
                try db.execute(sql: "DELETE FROM store_maintenance")
                try db.execute(
                    sql: "INSERT INTO artifact (id, profileID, kind, title, createdAt, updatedAt) VALUES (?, ?, 'editorTab', 'a', ?, ?)",
                    arguments: [artifact, profiles["mysql"], Date(), Date()]
                )
                for (index, version) in versions.enumerated() {
                    try db.execute(
                        sql: """
                            INSERT INTO artifact_version (id, artifactID, versionNumber, payload, resultSnapshotJSON, createdAt)
                            VALUES (?, ?, ?, ?, ?, ?)
                            """,
                        arguments: [UUID(), artifact, index + 1, version.payload, version.result, Date()]
                    )
                }
            }
            try queue.close()
        }

        let store = try BerryStore(path: path)

        let kept = try store.artifactVersions(artifactID: artifact)
        #expect(kept.map(\.payload) == [
            "SELECT 1; CREATE USER a IDENTIFIED BY '\(Self.mask)'", "ALTER USER a IDENTIFIED BY '\(Self.mask)'", versions[2].payload,
        ])
        let result = try #require(kept[0].resultSnapshotJSON)
        let object = try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: [[String: Any]]]
        let statements = try #require(object?["statements"])
        #expect(statements.map { $0["sql"] as? String } == ["SELECT 1", "CREATE USER a IDENTIFIED BY '\(Self.mask)'"])
        #expect(statements[0]["rows"] as? [[String]] == [["1"]])
        #expect(statements[1]["error"] as? String == "syntax error near '\(Self.mask)'")
        #expect(kept[1].resultSnapshotJSON == nil && kept[2].resultSnapshotJSON == plain)
        #expect(try !fileContains("hunter2", at: path))
        #expect(try pendingTasks(at: path).isEmpty)
    }

    /// A reader keeps the WAL from being emptied, so the work stays pending
    /// and the next start does it. The store opens either way.
    @Test func erasingWaitsForTheNextStartWhileAReaderHoldsTheWAL() throws {
        let (path, remove) = temporaryStore()
        defer { remove() }
        do {
            let (queue, profiles) = try queueBeforeMigration(path: path)
            try queue.write { try insert(entry("CREATE USER a IDENTIFIED BY 'hunter2'", profiles["mysql"]), into: $0) }
            try queue.close()
        }
        let reader = try DatabasePool(path: path, configuration: configuration())
        let snapshot = try reader.makeSnapshot()
        #expect(try snapshot.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM query_history") } == 1)

        #expect(try BerryStore(path: path).history(for: .all).count == 1)
        #expect(try pendingTasks(at: path) == ["erase-masked-passwords"])

        try snapshot.close()
        try reader.close()
        BerryStore.openedPaths.withLock { _ = $0.remove(path) }
        _ = try BerryStore(path: path)
        #expect(try pendingTasks(at: path).isEmpty)
        #expect(try !fileContains("hunter2", at: path))
    }

    @Test func aNewStoreHasNothingToErase() throws {
        let (path, remove) = temporaryStore()
        defer { remove() }
        _ = try BerryStore(path: path)
        #expect(try pendingTasks(at: path).isEmpty)
    }

    /// The vector table finds each chunk by its internal row number. A
    /// connection's chunks are deleted first, so the numbers have a gap that
    /// a rewrite could close.
    @Test func vectorsSurviveTheRewriteOfTheFile() throws {
        let (path, remove) = temporaryStore()
        defer { remove() }
        let profiles = [UUID(), UUID(), UUID()]
        func chunkNumbers(_ db: Database) throws -> [Int] {
            try Int.fetchAll(db, sql: "SELECT _rowid_ FROM schema_object_embedding_vector_chunks00 ORDER BY 1")
        }
        func vector(_ tilt: Float) -> [Float] {
            var values = Array(repeating: Float(0), count: BerryStore.schemaObjectEmbeddingDimension)
            values[0] = 1
            values[1] = tilt
            return values
        }
        do {
            let (queue, _) = try queueBeforeMigration(path: path)
            for (index, profile) in profiles.enumerated() {
                try queue.write { db in
                    for (name, tilt) in [("a\(index)", Float(1)), ("b\(index)", 5)] {
                        try db.execute(
                            sql: """
                                INSERT INTO schema_object (profileID, name, kind, fingerprint, searchName, firstSeen)
                                VALUES (?, ?, 'table', 'f', ?, ?)
                                """,
                            arguments: [profile, name, name, Date(timeIntervalSince1970: 1_000)]
                        )
                        try db.execute(
                            sql: "INSERT INTO schema_object_embedding(objectKey, profileID, embedding) VALUES (?, ?, ?)",
                            arguments: [
                                "\(profile.uuidString)#\(name)", profile.uuidString,
                                vector(tilt).withUnsafeBufferPointer { Data(buffer: $0) },
                            ]
                        )
                    }
                }
            }
            try queue.write {
                try $0.execute(
                    sql: "DELETE FROM schema_object_embedding WHERE profileID = ?", arguments: [profiles[0].uuidString]
                )
            }
            #expect(try queue.read(chunkNumbers) == [2, 3], "the first chunk must be gone for the numbers to have a gap")
            try queue.close()
        }

        let store = try BerryStore(path: path)
        #expect(try pendingTasks(at: path).isEmpty)
        #expect(try freePages(at: path) == 0)
        #expect(try DatabaseQueue(path: path, configuration: configuration()).read(chunkNumbers) == [2, 3])
        for index in 1...2 {
            #expect(try store.nearestSchemaObjects(profileID: profiles[index], to: vector(0), limit: 5).map(\.name)
                == ["a\(index)", "b\(index)"])
        }
    }
}
