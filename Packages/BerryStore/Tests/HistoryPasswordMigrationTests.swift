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
            for driver in ["postgres", "mysql", "sqlserver", "sqlite", "mongodb", "dynamodb"] {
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

        try BerryStore.migrator.migrate(queue, upTo: "v40-mask-history-passwords")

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

    /// The same for the texts of routines, whole and cut anywhere.
    @Test func readsEveryPrefixOfARoutine() {
        let start = "CREATE FUNCTION f() RETURNS void LANGUAGE plpgsql AS $$ BEGIN "
        let texts = Self.routines.map(\.sql) + [
            start + "EXECUTE format('ALTER ROLE a PASSWORD %L VALID UNTIL %2$L', 'mật khẩu', 'z'); END $$",
            start + "EXECUTE 'UPDATE t SET note = $1, api_key = $2' USING 'a', N'é' || E'\\'x'; END $$; SELECT 'token'",
            start + "v := 'Authorization: Bearer x1Y2z3A4'; PERFORM f(token => ('a'::text || 'b')); END $$",
            "CREATE FUNCTION f() RETURNS int LANGUAGE sql BEGIN ATOMIC SELECT 1; SELECT 'x' AS token; END; SELECT 1 -- token: 'é'",
            "CREATE PROCEDURE [a b].p @k nvarchar(9) = N'x' AS EXEC(N'UPDATE c SET token = N''ẩ''') EXEC dbo.q N'api_key', @v = N'y'",
            "CREATE PROCEDURE p AS EXEC xp_cmdshell 'bcp t out \"c:\\t\" -U sa -P x' EXEC sp_setapprole 'a', {Encrypt N'x'}, 'odbc'",
            "CREATE PROCEDURE p() BEGIN SET @k = CASE @token WHEN \"ộ\" THEN 'a' ELSE 'b' END; SET @c = AES_ENCRYPT('a', @k); /*! x */ END",
            "CREATE FUNCTION get_api_key() RETURNS text AS 'SELECT ''x'' || ''\(Self.mask)''' LANGUAGE sql",
            "CREATE EVENT e ON SCHEDULE EVERY 1 DAY DO INSERT INTO s (name, value) VALUES ('api_key', 'x'), ('b', \"it's\")",
        ]
        readEveryPrefix(of: texts, by: .routines) { _, _ in }
    }

    /// The same for other statements, which are read until they stay the same.
    @Test func readsEveryPrefixOfAStoredStatement() {
        let texts = Self.lookalikes.map(\.sql) + Self.statements.map(\.sql) + [
            "CREATE USER a IDENTIFIED WITH `p` BY _utf8mb4'mật khẩu', b IDENTIFIED BY U&\"x\"",
            "ALTER LOGIN [a]]b] WITH PASSWORD = N'o''x' OLD_PASSWORD = 'y' /* c /* d */ */",
            "SELECT 'password=hun' || 'ter' || '2', 'x' || 'y'", "ALTER ROLE a PASSWORD $p$x$p$ $$y$$; SELECT 1",
        ]
        readEveryPrefix(of: texts, by: .statements) { kept, driver in
            #expect(!HistoryPasswordMigration.Rule.statements.read(kept.sql, driver).hasPassword, "\(kept.sql)")
        }
    }

    private func readEveryPrefix(
        of texts: [String], by rule: HistoryPasswordMigration.Rule, _ check: (HistoryPasswordMigration.Masked, String?) -> Void
    ) {
        for text in texts {
            for length in 0...text.count {
                let sql = String(text.prefix(length))
                for driver in ["postgres", "mysql", "sqlserver", "sqlite", nil] {
                    let kept = rule.read(sql, driver)
                    #expect(kept.sql.hasPrefix(String(sql.prefix(3))) && kept.hasPassword == (kept.sql != sql))
                    _ = kept.message("error near '\(sql.suffix(9))'")
                    check(kept, driver)
                }
            }
        }
    }

    /// The hash groups the snapshots of one statement. It is computed from
    /// the text, so it follows the masked text, and a snapshot saved later
    /// joins the group. A plan does not stay beside a mask.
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
        expected.planJSON = nil
        #expect(try queue.read { try QueryReplaySnapshotRecord.fetchAll($0) } == [expected])
        let changesAgain = try queue.write { try HistoryPasswordMigration.maskPasswords($0, by: .statements) }
        #expect(!changesAgain)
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
            #expect(try pendingTasks(at: path) == ["erase-masked-passwords"], "opening the store does not wait for it")
            store.eraseDeletedContent()
            #expect(try !fileContains("hunter2", at: path))
        }
        #expect(try freePages(at: path) == 0)
        #expect(try pendingTasks(at: path).isEmpty)

        try leaveFreePages(at: path)
        let left = try freePages(at: path)
        try BerryStore(path: path).eraseDeletedContent()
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
            ("SELECT password FROM t WHERE note = 'kept'", plain),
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
        store.eraseDeletedContent()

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

    // MARK: Texts of routines

    private static let beforeRoutines = "v253-routines"
    private static let beforeStatements = "v254-mask-routine-texts"

    /// Texts with a routine, before and after, with their engine.
    private static let routines: [(driver: String?, sql: String, kept: String)] = [
        ("postgres", "CREATE FUNCTION f() RETURNS void LANGUAGE plpgsql AS $$ BEGIN v_token := 'hunter2'; v_note := 'kept'; END $$",
         "CREATE FUNCTION f() RETURNS void LANGUAGE plpgsql AS $$ BEGIN v_token := '\(mask)'; v_note := 'kept'; END $$"),
        ("postgres", "DO $$ BEGIN PERFORM set_config('app.api_key', 'hunter2', false); END $$",
         "DO $$ BEGIN PERFORM set_config('app.api_key', '\(mask)', false); END $$"),
        ("mysql", "CREATE PROCEDURE p() BEGIN SET @api_key = 'hunter2'; SET @note = 'kept'; END",
         "CREATE PROCEDURE p() BEGIN SET @api_key = '\(mask)'; SET @note = 'kept'; END"),
        ("sqlserver", "ALTER PROCEDURE p AS IF @token <> N'hunter2' PRINT 'kept'", "ALTER PROCEDURE p AS IF @token <> N'\(mask)' PRINT 'kept'"),
        ("sqlite", "CREATE TRIGGER t AFTER INSERT ON a BEGIN UPDATE c SET api_key = 'hunter2'; END",
         "CREATE TRIGGER t AFTER INSERT ON a BEGIN UPDATE c SET api_key = '\(mask)'; END"),
        (nil, "CREATE PROCEDURE p() BEGIN SET @api_key = 'hunter2'; END", "CREATE PROCEDURE p() BEGIN SET @api_key = '\(mask)'; END"),
    ]

    /// Statements that hold the words of a routine or of a secret, and stay.
    private static let noRoutines: [(driver: String, sql: String)] = lookalikes + [
        ("postgres", "SELECT * FROM functions WHERE token = 'hunter2'"),
        ("mysql", "BEGIN; UPDATE sessions SET api_key = 'hunter2' WHERE language = 'vi'; COMMIT"),
        ("postgres", "CREATE FUNCTION f() RETURNS int LANGUAGE sql AS $$ SELECT 1 $$"),
        ("mysql", "CREATE PROCEDURE p() BEGIN SET @api_key = '\(mask)'; END"),
        ("postgres", "DO $$ BEGIN PERFORM 1; END $$; SELECT * FROM sessions WHERE token = 'hunter2'"),
        ("postgres", "ALTER FUNCTION f() OWNER TO app; UPDATE sessions SET note = 'a' WHERE token = 'hunter2'"),
        ("mongodb", #"db.events.find({token: "hunter2"})"#),
    ]

    @Test func masksTheTextsOfRoutinesInHistory() throws {
        let (queue, profiles) = try queueBeforeMigration()
        try BerryStore.migrator.migrate(queue, upTo: Self.beforeRoutines)
        let count = Self.routines.count
        try queue.write { db in
            for item in Self.routines {
                try insert(entry(item.sql, item.driver.map { profiles[$0]! } ?? UUID(), error: "Incorrect syntax near 'hunter2'."), into: db)
            }
            for (driver, sql) in Self.noRoutines {
                try insert(entry(sql, profiles[driver], error: "syntax error near 'hunter2' in \(sql)"), into: db)
            }
        }
        let original = try rows(queue, "query_history")

        try BerryStore.migrator.migrate(queue, upTo: Self.beforeStatements)

        let migrated = try rows(queue, "query_history")
        #expect(migrated.count == original.count)
        for (index, item) in Self.routines.enumerated() {
            #expect(migrated[index]["sql"] as String == item.kept)
            #expect(migrated[index]["errorMessage"] as String? == "Incorrect syntax near '\(Self.mask)'.")
            for column in original[index].columnNames where column != "sql" && column != "errorMessage" {
                #expect(migrated[index][column] as DatabaseValue == original[index][column] as DatabaseValue, "\(column) of \(item.sql)")
            }
        }
        for (row, before) in zip(migrated[count...], original[count...]) {
            #expect(row == before, "\(before["sql"] as String)")
        }
        // What is masked already does not change.
        #expect(try queue.write { try HistoryPasswordMigration.maskPasswords($0, by: .routines) } == false)
        #expect(try rows(queue, "query_history") == migrated)
    }

    /// A replay, a saved tab with its result, and the file, which is written
    /// again. The text of an open tab is no part of this. A plan stays with a
    /// statement that stays.
    @Test(arguments: [
        (beforeRoutines, routines[2].sql, routines[2].kept), (beforeStatements, statements[1].sql, statements[1].kept),
    ] as [(String, String, String)])
    func masksReplaysAndArtifacts(before: String, sql: String, kept: String) throws {
        let (path, remove) = temporaryStore()
        defer { remove() }
        let artifact = UUID(), typed = "CREATE PROCEDURE p() BEGIN SET @api_key = 'typed'; END", plain = "SELECT * FROM t WHERE token = 'kept'"
        do {
            let (queue, profiles) = try queueBeforeMigration(path: path)
            let profile = try #require(profiles["mysql"])
            try BerryStore.migrator.migrate(queue, upTo: before)
            let statements = [["sql": "SELECT 1"], ["sql": sql, "error": "syntax error near 'hunter2'"]]
            let result = String(decoding: try JSONSerialization.data(withJSONObject: ["statements": statements]), as: UTF8.self)
            let versions: [(payload: String, result: String?)] = [("SELECT 1; \(sql)", result), (plain, nil)]
            try queue.write { db in
                try db.execute(sql: "PRAGMA secure_delete = OFF")
                try db.execute(sql: "DELETE FROM store_maintenance")
                for (statement, plan) in [(sql, #"{"filter":"hunter2"}"#), (plain, #"{"filter":"kept"}"#)] {
                    try insert(QueryReplaySnapshotRecord(
                        profileID: profile, queryHash: QueryReplayRecord.hash(of: statement), sql: statement,
                        ts: Date(timeIntervalSince1970: 1_000), durationMS: 1.5, planJSON: plan
                    ), into: db)
                }
                try db.execute(sql: "UPDATE query_replay SET keptPlan = planJSON, planKind = 'estimated'")
                try db.execute(
                    sql: "INSERT INTO artifact (id, profileID, kind, title, createdAt, updatedAt) VALUES (?, ?, 'editorTab', 'a', ?, ?)",
                    arguments: [artifact, profile, Date(), Date()]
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
                try db.execute(
                    sql: "INSERT INTO editor_session (id, title, text, updatedAt) VALUES (?, 'SQL 1', ?, ?)", arguments: [UUID(), typed, Date()]
                )
            }
            try queue.close()
        }

        let store = try BerryStore(path: path)
        store.eraseDeletedContent()

        let replays = try store.fetchForTesting("SELECT sql, queryHash, planJSON, keptPlan, planKind FROM query_replay ORDER BY rowid")
        #expect(replays.map { $0["sql"] as String } == [kept, plain])
        #expect(replays.map { $0["queryHash"] as String } == [kept, plain].map { QueryReplayRecord.hash(of: $0) })
        for column in ["planJSON", "keptPlan"] { #expect(replays.map { $0[column] as String? } == [nil, #"{"filter":"kept"}"#]) }
        #expect(replays.map { $0["planKind"] as String? } == [nil, "estimated"])
        let versions = try store.artifactVersions(artifactID: artifact)
        #expect(versions.map(\.payload) == ["SELECT 1; \(kept)", plain])
        let object = try JSONSerialization.jsonObject(with: Data(try #require(versions[0].resultSnapshotJSON).utf8)) as? [String: [[String: String]]]
        #expect(object?["statements"] == [["sql": "SELECT 1"], ["sql": kept, "error": "syntax error near '\(Self.mask)'"]])
        #expect(try store.fetchForTesting("SELECT text FROM editor_session").map { $0["text"] as String } == [typed])
        #expect(try !fileContains("hunter2", at: path))
        #expect(try pendingTasks(at: path).isEmpty)
    }

    /// A store without such a text does not write its file again.
    @Test func otherTextsOrderNoRewrite() throws {
        let (queue, profiles) = try queueBeforeMigration()
        try BerryStore.migrator.migrate(queue, upTo: Self.beforeRoutines)
        try queue.write { db in
            try db.execute(sql: "DELETE FROM store_maintenance")
            for (driver, sql) in Self.noRoutines { try insert(entry(sql, profiles[driver]), into: db) }
        }
        try BerryStore.migrator.migrate(queue, upTo: Self.beforeStatements)
        #expect(try queue.read { try String.fetchAll($0, sql: "SELECT task FROM store_maintenance") } == [])
    }

    // MARK: Other statements

    /// A statement and its message before and after, with the engine. A nil
    /// engine is a connection deleted since.
    typealias Stored = (driver: String?, sql: String, error: String?, kept: String, keptError: String?)

    private static let statements: [Stored] = [
        ("postgres", "UPDATE users SET name = 'ann', password = 'hunter2' WHERE id = 1", "value too long: 'hunter2'",
         "UPDATE users SET name = 'ann', password = '\(mask)' WHERE id = 1", "value too long: '\(mask)'"),
        ("mysql", "CREATE TABLE t (a int) ENGINE=FEDERATED CONNECTION='mysql://ann:hunter2@db:3306/shop/t'",
         "Can't connect to 'mysql://ann:hunter2@db:3306/shop/t'",
         "CREATE TABLE t (a int) ENGINE=FEDERATED CONNECTION='mysql://ann:\(mask)@db:3306/shop/t'",
         "Can't connect to 'mysql://ann:\(mask)@db:3306/shop/t'"),
        ("sqlserver", "ALTER DATABASE SCOPED CREDENTIAL c WITH IDENTITY = 'ann', SECRET = N'hunter2'", nil,
         "ALTER DATABASE SCOPED CREDENTIAL c WITH IDENTITY = 'ann', SECRET = N'\(mask)'", nil),
        ("postgres", "SELECT dblink_connect('host=db password=' || E'hunter2')", nil,
         "SELECT dblink_connect('host=db password=' || E'\(mask)')", nil),
        ("mysql", "SET PASSWORD FOR 'bob'@'%' = 'hunter2' REPLACE 'old'", "near 'REPLACE 'old'' at line 1",
         "SET PASSWORD FOR 'bob'@'%' = '\(mask)' REPLACE '\(mask)'", "near 'REPLACE '\(mask)'' at line 1"),
        (nil, #"SELECT 'a\', dblink('host=db password=hunter2')"#, nil, #"SELECT 'a\', dblink('host=db password=\#(mask)')"#, nil),
    ]

    /// Rows that stay: without a password, masked already, with a routine, or
    /// no SQL.
    private static let others: [(driver: String, sql: String, error: String?)] = [
        ("postgres", "SELECT * FROM users WHERE name = 'ann' AND password IS NOT NULL", "canceled near 'ann'"),
        ("postgres", "SELECT 1 -- the password of 'ann' is old", nil),
        ("mysql", "CREATE USER a X IDENTIFIED BY '\(mask)'", "near 'X IDENTIFIED BY '\(mask)'' at line 1"),
        ("postgres", "DO $$ BEGIN CREATE ROLE a PASSWORD '\(mask)'; END $$", nil),
        ("postgres", "DO $$ BEGIN PERFORM dblink_connect('host=db password=hunter2'); END $$", nil),
        ("mongodb", #"db.users.find({password: "hunter2"})"#, "syntax error near 'hunter2'"),
        ("mongodb", #"{"query":{"match":{"password":"hunter2","role":"create user"}}}"#, nil),
    ]

    @Test func masksOtherStatementsInHistory() throws {
        let others: [Stored] = Self.others.map { ($0.driver, $0.sql, $0.error, $0.sql, $0.error) }
        try expectKept(Self.statements + others)
    }

    /// A store that has neither step yet runs them one after the other.
    @Test func bothKindsAreReadInOneOpening() throws {
        let (queue, profiles) = try queueBeforeMigration()
        try BerryStore.migrator.migrate(queue, upTo: "v247-connection-names")
        let routine = Self.routines[0], statement = Self.statements[0]
        try queue.write { db in
            for sql in [routine.sql, statement.sql] { try insert(entry(sql, profiles["postgres"]), into: db) }
        }
        try BerryStore.migrator.migrate(queue)
        #expect(try rows(queue, "query_history").map { $0["sql"] as String } == [routine.kept, statement.kept])
        for rule in [HistoryPasswordMigration.Rule.routines, .statements] {
            let changesAgain = try queue.write { try HistoryPasswordMigration.maskPasswords($0, by: rule) }
            #expect(!changesAgain)
        }
    }

    /// A step that stops at one row changes no row, and the step before it
    /// stays. The next opening goes on where it stopped.
    @Test func aStepThatStopsIsDoneAtTheNextOpening() throws {
        let (path, remove) = temporaryStore()
        defer { remove() }
        let routine = Self.routines[0], first = Self.statements[0], last = Self.statements[3]
        let original: [Row]
        do {
            let (queue, profiles) = try queueBeforeMigration(path: path)
            try BerryStore.migrator.migrate(queue, upTo: LastReleaseStore.version)
            try queue.write { db in
                for sql in [routine.sql, first.sql, last.sql] { try insert(entry(sql, profiles["postgres"]), into: db) }
                try db.execute(sql: """
                    CREATE TRIGGER stop BEFORE UPDATE ON query_history WHEN OLD.rowid = \(db.lastInsertedRowID)
                    BEGIN SELECT RAISE(ABORT, 'stopped'); END
                    """)
            }
            original = try rows(queue, "query_history")
            try queue.close()
        }

        let error = #expect(throws: BerryStore.OpenError.self) { _ = try BerryStore(path: path) }

        guard case let .migrationFailed(step, reason) = try #require(error) else { return }
        #expect(step == "v255-read-history-again" && reason.contains("stopped"))
        do {
            let queue = try DatabaseQueue(path: path, configuration: configuration())
            let applied = try queue.read { try String.fetchSet($0, sql: "SELECT identifier FROM grdb_migrations") }
            #expect(applied.contains(Self.beforeStatements) && !applied.contains(step))
            let left = try rows(queue, "query_history")
            #expect(left.first?["sql"] as String? == routine.kept)
            #expect(Array(left.dropFirst()) == Array(original.dropFirst()))
            try queue.write { try $0.execute(sql: "DROP TRIGGER stop") }
            try queue.close()
        }

        let store = try BerryStore(path: path)

        let kept = try store.fetchForTesting("SELECT sql FROM query_history ORDER BY rowid").map { $0["sql"] as String }
        #expect(kept == [routine.kept, first.kept, last.kept])
    }

    /// A NUL, a byte that is no UTF-8 and the start of a character that does not
    /// go on. A text without a password keeps each of its bytes.
    @Test(arguments: [[0x00], [0xFF], [0xE2, 0x80]] as [[UInt8]])
    func readsATextWithOddBytes(odd: [UInt8]) throws {
        let (path, remove) = temporaryStore()
        defer { remove() }
        // The odd bytes stand in the place of `~`.
        let cases: [(sql: String, hasPassword: Bool)] = [
            ("SELECT password FROM t WHERE note = 'a~b'", false),
            ("SELECT 'a~b', password FROM t", false),
            ("UPDATE t SET password = 'hunter2', note = 'a~b'", true),
            ("UPDATE t SET note = 'a~b', password = 'hunter2'", true),
        ]
        let errors = [nil, "value too long: 'hunter2'"]
        do {
            let (queue, profiles) = try queueBeforeMigration(path: path)
            try BerryStore.migrator.migrate(queue, upTo: LastReleaseStore.version)
            try queue.write { db in
                for item in cases {
                    let bytes = item.sql.utf8.split(separator: UInt8(ascii: "~")).joined(separator: odd)
                    for error in errors {
                        try insert(entry("", profiles["postgres"], error: error), into: db)
                        try db.execute(
                            sql: "UPDATE query_history SET sql = CAST(? AS TEXT) WHERE rowid = ?",
                            arguments: [Data(bytes), db.lastInsertedRowID]
                        )
                    }
                }
            }
            try queue.close()
        }
        func stored() throws -> [(sql: String, error: String?)] {
            let queue = try DatabaseQueue(path: path, configuration: configuration())
            return try queue.read { try Row.fetchAll($0, sql: "SELECT hex(sql) AS sql, errorMessage FROM query_history ORDER BY rowid") }
                .map { ($0["sql"], $0["errorMessage"]) }
        }
        let original = try stored()

        _ = try BerryStore(path: path)

        let kept = try stored()
        func hex(_ text: String) -> String { text.utf8.map { String(format: "%02X", $0) }.joined() }
        #expect(kept.count == cases.count * errors.count)
        for (index, (now, before)) in zip(kept, original).enumerated() {
            let item = cases[index / errors.count]
            guard item.hasPassword else {
                #expect(now.sql == before.sql && now.error == before.error, "\(item.sql)")
                continue
            }
            #expect(!now.sql.contains(hex("hunter2")) && now.sql.contains(hex("password = '\(Self.mask)'")), "\(item.sql)")
            #expect(now.error == before.error.map { _ in "value too long: '\(Self.mask)'" }, "\(item.sql)")
        }
    }

    /// The step holds one text at a time, whatever its length.
    @Test func readsAVeryLongStatement() throws {
        let (queue, profiles) = try queueBeforeMigration()
        try BerryStore.migrator.migrate(queue, upTo: LastReleaseStore.version)
        let note = String(repeating: "a", count: 1 << 20)
        try queue.write { db in
            try insert(entry("UPDATE t SET note = '\(note)', password = 'hunter2'", profiles["postgres"]), into: db)
        }
        try BerryStore.migrator.migrate(queue)
        let kept = try queue.read { try String.fetchOne($0, sql: "SELECT sql FROM query_history") }
        let isMasked = kept == "UPDATE t SET note = '\(note)', password = '\(Self.mask)'"
        #expect(isMasked)
    }

    /// Nothing tells what such a result repeats of a statement that changes.
    @Test func aResultThatIsNoJSONGoesWithThePassword() throws {
        let update = Self.statements[0], plain = "SELECT password FROM t"
        let kept = try keptVersions(of: [(update.sql, "no JSON"), (plain, "no JSON")], driver: "postgres")
        #expect(kept.map(\.payload) == [update.kept, plain])
        #expect(kept.map(\.result) == [nil, "no JSON"])
    }

    /// Puts the rows into a store and compares them with what the migration
    /// makes of them. A second run changes nothing.
    func expectKept(_ cases: [Stored]) throws {
        let (queue, profiles) = try queueBeforeMigration()
        try BerryStore.migrator.migrate(queue, upTo: Self.beforeStatements)
        try queue.write { db in
            for item in cases {
                try insert(entry(item.sql, item.driver.map { profiles[$0]! } ?? UUID(), error: item.error), into: db)
            }
        }
        let original = try rows(queue, "query_history")

        try BerryStore.migrator.migrate(queue)

        let migrated = try rows(queue, "query_history")
        #expect(migrated.count == cases.count)
        for (item, (row, before)) in zip(cases, zip(migrated, original)) {
            #expect(row["sql"] as String == item.kept)
            #expect(row["errorMessage"] as String? == item.keptError)
            for column in before.columnNames where column != "sql" && column != "errorMessage" {
                #expect(row[column] as DatabaseValue == before[column] as DatabaseValue, "\(column) of \(item.sql)")
            }
        }
        let changesAgain = try queue.write { try HistoryPasswordMigration.maskPasswords($0, by: .statements) }
        #expect(!changesAgain)
        #expect(try rows(queue, "query_history") == migrated)
    }

    /// A store without a statement to mask does not write its file again.
    @Test func statementsThatStayOrderNoRewrite() throws {
        let (queue, profiles) = try queueBeforeMigration()
        try BerryStore.migrator.migrate(queue, upTo: Self.beforeStatements)
        try queue.write { db in
            try db.execute(sql: "DELETE FROM store_maintenance")
            for item in Self.others { try insert(entry(item.sql, profiles[item.driver]), into: db) }
        }
        try BerryStore.migrator.migrate(queue)
        #expect(try queue.read { try String.fetchAll($0, sql: "SELECT task FROM store_maintenance") } == [])
    }

    /// A save of a plan alone is nothing without it. With a note it stays, and
    /// is listed so that the note can be read and the save deleted.
    @Test func aSaveOfAPlanAloneGoesWithItsPlan() throws {
        let (path, remove) = temporaryStore()
        defer { remove() }
        let masked = Self.statements[0], plain = "SELECT password FROM t"
        let cases: [(sql: String, note: String?, isPlanOnly: Bool)] = [
            (masked.sql, nil, true), (masked.sql, "kept", true), (masked.sql, nil, false), (plain, nil, true),
        ]
        do {
            let (queue, profiles) = try queueBeforeMigration(path: path)
            let profile = try #require(profiles["postgres"])
            try BerryStore.migrator.migrate(queue, upTo: Self.beforeStatements)
            try queue.write { db in
                for (index, item) in cases.enumerated() {
                    try QueryReplaySnapshotRecord(
                        profileID: profile, queryHash: QueryReplayRecord.hash(of: item.sql), sql: item.sql,
                        ts: Date(timeIntervalSince1970: Double(index)), durationMS: 1.5, planKind: .estimated,
                        keptPlan: "{}", note: item.note, isPlanOnly: item.isPlanOnly
                    ).insert(db)
                }
            }
            try queue.close()
        }

        let store = try BerryStore(path: path)

        let saves = try store.fetchForTesting("SELECT sql, note, keptPlan FROM query_replay ORDER BY ts")
        #expect(saves.map { $0["sql"] as String } == [masked.kept, masked.kept, plain])
        #expect(saves.map { $0["note"] as String? } == ["kept", nil, nil])
        #expect(saves.map { $0["keptPlan"] as String? } == [nil, nil, "{}"])
        let listed = try store.savedPlans()
        #expect(listed.map(\.sql) == [plain, masked.kept] && listed.map(\.note) == [nil, "kept"])
        let noted = try #require(listed.last)
        #expect(try store.savedPlans(of: (noted.profileID, QueryReplayRecord.hash(of: noted.sql))).isEmpty)
        let changesAgain = try store.write { try HistoryPasswordMigration.maskPasswords($0, by: .statements) }
        #expect(!changesAgain)
        try store.deleteQueryReplaySnapshots(ids: [noted.id])
        #expect(try store.savedPlans().map(\.sql) == [plain])
    }

    /// The result of a script repeats each statement, those with a routine and
    /// the others. One without a password stays byte for byte.
    @Test func masksEachStatementInAResult() throws {
        let block = "DO $$ BEGIN PERFORM dblink_connect('host=db password=hunter2'); END $$", update = Self.statements[0]
        let keptBlock = block.replacingOccurrences(of: "hunter2", with: Self.mask)
        func result(_ block: String, _ update: String, _ error: String) throws -> String {
            let statements = [["sql": block], ["sql": update, "error": error]]
            return String(decoding: try JSONSerialization.data(withJSONObject: ["statements": statements]), as: UTF8.self)
        }
        let written = try result(block, update.sql, "value too long: 'hunter2'")
        let plain = #"{"statements":  [{"sql":"SELECT password FROM t",  "rows":[["1"]]}]}"#
        let kept = try keptVersions(of: [
            ("\(block); \(update.sql)", written), ("\(keptBlock); \(update.kept)", written), ("SELECT password FROM t; DO $$ BEGIN END $$", plain),
        ], driver: "postgres")
        #expect(kept.map(\.payload) == ["\(keptBlock); \(update.kept)", "\(keptBlock); \(update.kept)", "SELECT password FROM t; DO $$ BEGIN END $$"])
        for version in kept.prefix(2) {
            let object = try JSONSerialization.jsonObject(with: Data(try #require(version.result).utf8)) as? [String: [[String: String]]]
            #expect(object?["statements"] == [["sql": keptBlock], ["sql": update.kept, "error": "value too long: '\(Self.mask)'"]])
        }
        #expect(kept.last?.result == plain)
    }

    /// The versions of an artifact after both migrations. A second run changes
    /// nothing.
    func keptVersions(of versions: [(payload: String, result: String)], driver: String) throws -> [(payload: String, result: String?)] {
        let (queue, profiles) = try queueBeforeMigration(), artifact = UUID()
        try BerryStore.migrator.migrate(queue, upTo: Self.beforeRoutines)
        try queue.write { db in
            try db.execute(
                sql: "INSERT INTO artifact (id, profileID, kind, title, createdAt, updatedAt) VALUES (?, ?, 'editorTab', 'a', ?, ?)",
                arguments: [artifact, profiles[driver], Date(), Date()]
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
        try BerryStore.migrator.migrate(queue)
        let migrated = try rows(queue, "artifact_version")
        let tasks = try queue.write { db in
            try db.execute(sql: "DELETE FROM store_maintenance")
            try ArtifactPasswordMigration.maskPasswords(db, by: .statements)
            return try String.fetchAll(db, sql: "SELECT task FROM store_maintenance")
        }
        #expect(tasks.isEmpty)
        #expect(try rows(queue, "artifact_version") == migrated)
        return migrated.map { ($0["payload"], $0["resultSnapshotJSON"]) }
    }

    /// The time to open a store with a long history, of which one row in ten
    /// changes, and what it adds to the file. `BERRYDB_PERF` starts it.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BERRYDB_PERF"] != nil), .serialized, arguments: [5_000, 50_000])
    func opensALongHistory(count: Int) throws {
        let (path, remove) = temporaryStore()
        defer { remove() }
        do {
            let (queue, profiles) = try queueBeforeMigration(path: path)
            try BerryStore.migrator.migrate(queue, upTo: Self.beforeStatements)
            let filler = String(repeating: "a, ", count: 300)
            try queue.write { db in
                try db.execute(sql: "DELETE FROM store_maintenance")
                for index in 0..<count {
                    let value = index % 10 == 0 ? "password = 'hunter2'" : "note = 'password'"
                    try insert(entry("UPDATE users SET \(value) WHERE id = \(index) /* \(filler)*/", profiles["postgres"]), into: db)
                }
            }
            try queue.close()
        }
        func size() -> Int {
            ["", "-wal"].reduce(0) { $0 + (FileManager.default.contents(atPath: path + $1)?.count ?? 0) }
        }
        let clock = ContinuousClock(), before = size(), start = clock.now
        let store = try BerryStore(path: path)
        let opened = clock.now, after = size()
        store.eraseDeletedContent()
        print("\(count) rows: opened in \(opened - start), rewritten in \(clock.now - opened), \(before) then \(after) then \(size()) bytes")
        let masked = try store.fetchForTesting("SELECT COUNT(*) AS count FROM query_history WHERE sql LIKE '%\(Self.mask)%'")
        #expect(masked.map { $0["count"] as Int } == [count / 10])
        #expect(try !fileContains("hunter2", at: path))
    }

    /// A reader keeps the WAL from being emptied, so that part stays pending
    /// for a later start. The file is not rewritten a second time.
    @Test func emptyingTheWALWaitsForAReader() throws {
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

        do {
            let store = try BerryStore(path: path)
            let isRepeated = store.eraseDeletedContent()
            #expect(isRepeated, "the reader can be gone the next time")
            #expect(try store.history(for: .all).count == 1)
        }
        #expect(try pendingTasks(at: path) == ["empty-wal"])

        try snapshot.close()
        try reader.close()
        try leaveFreePages(at: path)
        let left = try freePages(at: path)
        try BerryStore(path: path).eraseDeletedContent()
        #expect(try pendingTasks(at: path).isEmpty)
        #expect(try left > 0 && freePages(at: path) == left)
        #expect(try !fileContains("hunter2", at: path))
    }

    private static let plenty = Int.max / 4

    /// Nothing starts without the space for it. A try counts before it starts,
    /// so one that is killed does not run again at every start.
    @Test func theRewriteIsTriedAFewTimesAndThenLater() throws {
        let (path, remove) = temporaryStore()
        defer { remove() }
        let store = try BerryStore(path: path)
        let start = Date(timeIntervalSince1970: 100 * 86_400)
        func order() throws {
            try store.executeForTesting("INSERT OR IGNORE INTO store_maintenance (task) VALUES ('erase-masked-passwords')")
        }
        func tasks() throws -> [String] {
            try store.fetchForTesting(
                "SELECT task || ' ' || tries AS task FROM store_maintenance WHERE task <> 'empty-wal' ORDER BY task"
            ).map { $0["task"] }
        }
        /// As a try that is killed: it starts, and nothing comes after it.
        func starts(day: Double, free: Int? = Self.plenty) throws -> Bool {
            try store.write { db in
                try BerryStore.startsRewrite(db, now: start.addingTimeInterval(day * 86_400)) { _ in free }
            }
        }
        #expect(try !starts(day: 0), "nothing was ordered")

        try order()
        #expect(try !starts(day: 0, free: nil) && !starts(day: 0, free: 64 << 20))
        #expect(try tasks() == ["rewrite-file 0"])

        #expect(try starts(day: 0))
        #expect(try tasks() == ["rewrite-file 1"])
        #expect(try starts(day: 0) && starts(day: 0))
        #expect(try tasks() == ["rewrite-file 0"])
        try order()
        #expect(try !starts(day: 0) && !starts(day: 6), "a new order does not end the pause")
        #expect(try starts(day: 7))
        #expect(try tasks() == ["rewrite-file 1"])

        #expect(try starts(day: 7) && starts(day: 7) && !starts(day: 8))
        #expect(try starts(day: -1), "the end of the pause was written while the clock was wrong")

        // One that gave way to a write is no try.
        #expect(try tasks() == ["rewrite-file 1"])
        #expect(try starts(day: 7) && starts(day: 7))
        for left in [2, 1, 0] {
            try store.write { try BerryStore.takeBackTry($0) }
            #expect(try tasks() == ["rewrite-file \(left)"])
        }

        store.eraseDeletedContent(now: start.addingTimeInterval(7 * 86_400)) { _ in Self.plenty }
        #expect(try pendingTasks(at: path).isEmpty)
    }

    /// The store says so from the order on. A person can then ask for the
    /// rewrite before the next start of the app.
    @Test func aLargeFileIsNotRewritten() throws {
        let (path, remove) = temporaryStore()
        defer { remove() }
        let store = try BerryStore(path: path)
        let writer = try #require(store.dbWriter)
        let setting = try writer.writeWithoutTransaction { try Int.fetchOne($0, sql: "PRAGMA secure_delete") }
        #expect(setting == 1)
        #expect(try store.deletedContent() == .erased)

        // Each longer than a page.
        let long = (0..<400).map { _ in UUID().uuidString }.joined()
        let pieces = [long.prefix(36), long.dropFirst(7_200).prefix(36), long.suffix(36)].map(String.init)
        try store.write { try insert(entry("SELECT '\(long)'", nil), into: $0) }
        try store.executeForTesting("DELETE FROM query_history")
        try order(in: store)
        #expect(try store.deletedContent() == .waiting && store.deletedContent(limit: 1) == .fileTooLarge)

        // The copies in the WAL stay as long as somebody reads it.
        let reader = try DatabasePool(path: path, configuration: configuration())
        let snapshot = try reader.makeSnapshot()
        _ = try snapshot.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM query_history") }
        let isRepeated = store.eraseDeletedContent(now: Date(), limit: 1) { _ in Self.plenty }
        #expect(isRepeated)
        #expect(try Set(pendingTasks(at: path)) == ["rewrite-file", "empty-wal"])
        #expect(try store.deletedContent(limit: 1) == .fileTooLarge)
        try snapshot.close()
        try reader.close()

        let isRepeatedLater = store.eraseDeletedContent(now: Date(), limit: 1) { _ in Self.plenty }
        #expect(!isRepeatedLater)
        #expect(try pendingTasks(at: path) == ["rewrite-file"])
        #expect(try store.deletedContent(limit: 1) == .fileTooLarge && store.deletedContent() == .waiting)
        for piece in pieces { #expect(try !fileContains(piece, at: path)) }

        // What is deleted now is in the WAL again.
        try order(in: store)
        #expect(try store.deletedContent(limit: 1) == .fileTooLarge)
        store.eraseDeletedContent(now: Date(), limit: 1) { _ in Self.plenty }
        #expect(try store.deletedContent(limit: 1) == .fileTooLarge)

        let isLeft = store.eraseDeletedContent()
        #expect(!isLeft)
        #expect(try store.deletedContent() == .erased)

        // No rewrite is left, whatever the size.
        try store.executeForTesting("INSERT INTO store_maintenance (task) VALUES ('empty-wal')")
        #expect(try store.deletedContent(limit: 1) == .waiting)
    }

    private func order(in store: BerryStore) throws {
        try store.executeForTesting("INSERT INTO store_maintenance (task) VALUES ('erase-masked-passwords')")
    }

    /// Neither the size of the file nor the pause stops a rewrite that a
    /// person asks for. The space for it is still needed.
    @Test func aPersonCanAskForTheRewrite() throws {
        let (path, remove) = temporaryStore()
        defer { remove() }
        let store = try BerryStore(path: path)
        let now = Date(timeIntervalSince1970: 100 * 86_400)
        try leaveFreePages(at: path)
        try order(in: store)
        store.eraseDeletedContent(now: now, limit: 1) { _ in Self.plenty }
        try store.write {
            try $0.execute(sql: "UPDATE store_maintenance SET notBefore = ?", arguments: [now.addingTimeInterval(86_400)])
        }
        store.eraseDeletedContent(now: now) { _ in Self.plenty }
        #expect(try pendingTasks(at: path) == ["rewrite-file"], "the pause is not over")

        #expect(throws: BerryStore.NotEnoughSpace.self) { try store.rewriteFile(now: now, limit: nil) { _ in 0 } }
        #expect(throws: BerryStore.NotEnoughSpace.self) { try store.rewriteFile(now: now, limit: nil) { _ in nil } }
        #expect(try store.fetchForTesting("SELECT tries FROM store_maintenance").map { $0["tries"] as Int } == [0])
        #expect(try freePages(at: path) > 0)

        let isRepeated = try store.rewriteFile(now: now, limit: nil) { _ in Self.plenty }
        #expect(!isRepeated)
        #expect(try freePages(at: path) == 0)
        #expect(try store.deletedContent() == .erased)
    }

    /// "Reset local data" removes the file while the app still runs.
    @Test func aRemovedFileIsNotCreatedAgain() throws {
        let (path, remove) = temporaryStore()
        defer { remove() }
        let store = try BerryStore(path: path)
        try order(in: store)
        remove()
        let isRepeated = store.eraseDeletedContent()
        #expect(!isRepeated && !FileManager.default.fileExists(atPath: path))
    }

    /// One that finds the file in use is no try, and leaves the order.
    @Test func aRewriteThatGivesWayIsNoTry() throws {
        let (path, remove) = temporaryStore()
        defer { remove() }
        let store = try BerryStore(path: path)
        try order(in: store)
        let other = try DatabaseQueue(path: path, configuration: configuration())
        let isRepeated = try BerryStore.givingWay(other, at: path) { _ in store.eraseDeletedContent() }
        #expect(isRepeated)
        let rows = try store.fetchForTesting("SELECT task, tries FROM store_maintenance ORDER BY task")
        #expect(rows.map { $0["task"] as String } == ["empty-wal", "rewrite-file"])
        #expect(rows.map { $0["tries"] as Int } == [0, 0])

        let isLeft = store.eraseDeletedContent()
        #expect(!isLeft)
        #expect(try store.deletedContent() == .erased)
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
        store.eraseDeletedContent()
        #expect(try pendingTasks(at: path).isEmpty)
        #expect(try freePages(at: path) == 0)
        #expect(try DatabaseQueue(path: path, configuration: configuration()).read(chunkNumbers) == [2, 3])
        for index in 1...2 {
            #expect(try store.nearestSchemaObjects(profileID: profiles[index], to: vector(0), limit: 5).map(\.name)
                == ["a\(index)", "b\(index)"])
        }
    }
}
