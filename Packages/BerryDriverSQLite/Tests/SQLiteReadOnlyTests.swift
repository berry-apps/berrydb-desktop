import BerryDriverKit
import Foundation
import SQLite3
import Testing

@testable import BerryDriverSQLite

/// The read-only path of the SQLite driver against a temporary file, the way
/// the app opens a second connection to the file a session already has open.
@Suite("SQLite read-only connection")
struct SQLiteReadOnlyTests {
    /// Runs `body` with a file holding one table with one row, its session
    /// connection, and a second connection prepared for read-only statements;
    /// closes both and removes the file afterwards.
    private func withOpened(
        _ body: (_ main: SQLiteConnection, _ readOnly: SQLiteConnection) async throws -> Void
    ) async throws {
        let path = NSTemporaryDirectory() + "berrydb-readonly-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        let main = try SQLiteConnection(path: path)
        let readOnly = try SQLiteConnection(path: path)
        do {
            try await drain(main.execute("CREATE TABLE t (id INTEGER PRIMARY KEY)"))
            try await drain(main.execute("INSERT INTO t (id) VALUES (1)"))
            try await readOnly.prepareReadOnly()
            try await body(main, readOnly)
        } catch {
            await main.close()
            await readOnly.close()
            try? FileManager.default.removeItem(atPath: path)
            throw error
        }
        await main.close()
        await readOnly.close()
        try? FileManager.default.removeItem(atPath: path)
    }

    @discardableResult
    private func drain(_ stream: AsyncThrowingStream<ResultEvent, Error>) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in stream {
            if case let .rows(batch) = event { rows += batch }
        }
        return rows
    }

    private func count(on connection: SQLiteConnection) async throws -> [[BerryValue]] {
        try await drain(connection.execute("SELECT count(*) FROM t"))
    }

    @Test func prepareTurnsQueryOnlyOnAndReadsItBack() async throws {
        try await withOpened { _, readOnly in
            let mode = try await drain(readOnly.executeReadOnly("SELECT query_only FROM pragma_query_only()", timeout: .seconds(5)))

            #expect(mode == [[.int(1)]])
        }
    }

    @Test func aReadReturnsItsRows() async throws {
        try await withOpened { _, readOnly in
            let rows = try await drain(readOnly.executeReadOnly("SELECT id FROM t", timeout: .seconds(5)))

            #expect(rows == [[.int(1)]])
        }
    }

    /// A plan is made without a look at the file, so nothing else tells this
    /// connection of an index made on the session's own.
    @Test func aPlanFollowsASchemaChangedOnTheOtherConnection() async throws {
        try await withOpened { main, readOnly in
            func plan(_ sql: String) async throws -> String {
                let rows = try await drain(readOnly.executeReadOnly("EXPLAIN QUERY PLAN \(sql)", timeout: .seconds(5)))
                return rows.compactMap { $0.last?.displayString }.joined()
            }
            try await drain(main.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT)"))
            let sql = "SELECT * FROM users WHERE email = 'a'"
            #expect(try await plan(sql).contains("SCAN"))

            try await drain(main.execute("CREATE INDEX users_email ON users (email)"))
            #expect(try await plan(sql).contains("users_email"))

            try await drain(main.execute("DROP INDEX users_email"))
            #expect(try await plan(sql).contains("SCAN"))
        }
    }

    /// The file cannot be read then, but a plan needs no read of it.
    @Test func aPlanIsMadeWhileTheOtherConnectionLocksTheFile() async throws {
        try await withOpened { main, readOnly in
            let explain = "EXPLAIN QUERY PLAN SELECT * FROM t"
            try await drain(readOnly.executeReadOnly(explain, timeout: .seconds(5)))
            try await drain(readOnly.execute("PRAGMA busy_timeout = 0"))
            try await drain(main.execute("BEGIN EXCLUSIVE"))
            await #expect(throws: DriverError.self) {
                try await drain(readOnly.executeReadOnly("SELECT id FROM t", timeout: .seconds(5)))
            }

            let rows = try await drain(readOnly.executeReadOnly(explain, timeout: .seconds(5)))

            #expect(!rows.isEmpty)
            try await drain(main.execute("ROLLBACK"))
        }
    }

    /// A WITH may lead an INSERT (https://www.sqlite.org/lang_with.html), so
    /// this write starts like a read and reaches the database.
    @Test func aWriteIsRefusedByTheDatabase() async throws {
        try await withOpened { main, readOnly in
            let error = await #expect(throws: DriverError.self) {
                try await drain(readOnly.executeReadOnly(Self.write(2), timeout: .seconds(5)))
            }

            guard case let .queryFailed(_, code, _)? = error else {
                Issue.record("expected queryFailed, got \(String(describing: error))")
                return
            }
            #expect(code == SQLITE_READONLY)
            let remaining = try await count(on: main)
            #expect(remaining == [[.int(1)]])
        }
    }

    private static func write(_ id: Int) -> String {
        "WITH new(id) AS (SELECT \(id)) INSERT INTO t (id) SELECT id FROM new"
    }

    /// A statement that does not start like a read never reaches the
    /// database, `PRAGMA query_only = OFF` included.
    @Test func aStatementThatDoesNotStartLikeAReadIsRefusedBeforeItRuns() async throws {
        try await withOpened { main, readOnly in
            for sql in ["INSERT INTO t (id) VALUES (2)", "PRAGMA query_only = OFF", "ATTACH ':memory:' AS other"] {
                let error = await #expect(throws: DriverError.self, "\(sql)") {
                    try await drain(readOnly.executeReadOnly(sql, timeout: .seconds(5)))
                }
                guard case let .queryFailed(message, code, _)? = error else {
                    Issue.record("\(sql): expected queryFailed, got \(String(describing: error))")
                    continue
                }
                #expect(code == nil && message.hasPrefix("The read-only connection "), "\(sql): \(message)")
            }

            let mode = try await drain(readOnly.executeReadOnly("SELECT query_only FROM pragma_query_only()", timeout: .seconds(5)))
            let remaining = try await count(on: main)
            #expect(mode == [[.int(1)]])
            #expect(remaining == [[.int(1)]])
        }
    }

    /// Compiling `PRAGMA query_only = OFF` turns the mode off, and the check
    /// for a second statement compiles it before refusing the text; the next
    /// statement must still run read-only.
    @Test func turningTheModeOffDoesNotCarryToTheNextStatement() async throws {
        try await withOpened { main, readOnly in
            _ = try? await drain(readOnly.executeReadOnly("SELECT 1; PRAGMA query_only = OFF", timeout: .seconds(5)))
            let error = await #expect(throws: DriverError.self) {
                try await drain(readOnly.executeReadOnly(Self.write(3), timeout: .seconds(5)))
            }

            guard case let .queryFailed(_, code, _)? = error else {
                Issue.record("expected queryFailed, got \(String(describing: error))")
                return
            }
            let remaining = try await count(on: main)
            #expect(code == SQLITE_READONLY)
            #expect(remaining == [[.int(1)]])
        }
    }

    /// The session's own driver runs every statement in a text; the read-only
    /// path runs one, and refuses a text with more rather than run the first.
    @Test func aTextWithASecondStatementIsRefusedAndNothingRuns() async throws {
        try await withOpened { main, readOnly in
            await #expect(throws: DriverError.self) {
                try await drain(readOnly.executeReadOnly("SELECT 1; SELECT 2", timeout: .seconds(5)))
            }
            await #expect(throws: DriverError.self) {
                try await drain(readOnly.executeReadOnly(
                    "SELECT 1; PRAGMA query_only = OFF; INSERT INTO t (id) VALUES (4)", timeout: .seconds(5)
                ))
            }

            let remaining = try await count(on: main)
            #expect(remaining == [[.int(1)]])
        }
    }

    /// Auto-LIMIT keeps a trailing semicolon, and an editor statement can end
    /// in a comment; neither is a second statement.
    @Test func aTrailingSemicolonOrCommentIsOneStatement() async throws {
        try await withOpened { _, readOnly in
            let limited = try await drain(readOnly.executeReadOnly("SELECT id FROM t LIMIT 1000;", timeout: .seconds(5)))
            let lineComment = try await drain(readOnly.executeReadOnly("SELECT id FROM t; -- first row\n", timeout: .seconds(5)))
            let blockComment = try await drain(readOnly.executeReadOnly("SELECT id FROM t /* done */", timeout: .seconds(5)))

            #expect(limited == [[.int(1)]])
            #expect(lineComment == [[.int(1)]])
            #expect(blockComment == [[.int(1)]])
        }
    }

    @Test func parametersBindInOrder() async throws {
        try await withOpened { _, readOnly in
            let rows = try await drain(readOnly.executeReadOnly(
                "SELECT ?, ?, ?, ?, ? IS NULL", parameters: [.int(9_000_000_000), .double(2.5), .bool(true), .text("x"), .null],
                timeout: .seconds(5)
            ))
            #expect(rows == [[.int(9_000_000_000), .double(2.5), .int(1), .text("x"), .int(1)]])
        }
    }

    @Test func aParameterCountMismatchFails() async throws {
        try await withOpened { _, readOnly in
            let tooFew = await #expect(throws: DriverError.self) {
                try await drain(readOnly.executeReadOnly("SELECT ?, ?", parameters: [.int(1)], timeout: .seconds(5)))
            }
            let tooMany = await #expect(throws: DriverError.self) {
                try await drain(readOnly.executeReadOnly("SELECT ?", parameters: [.int(1), .int(2)], timeout: .seconds(5)))
            }

            #expect(tooFew?.detail == "The statement has 2 placeholders and 1 parameter was given.")
            #expect(tooMany?.detail == "The statement has 1 placeholder and 2 parameters were given.")
        }
    }

    /// SQLite numbers a named placeholder by where it first appears
    /// (https://www.sqlite.org/c3ref/bind_blob.html), so `$2` would take the
    /// first value.
    @Test func aNamedPlaceholderIsRefused() async throws {
        try await withOpened { _, readOnly in
            for sql in ["SELECT $2, $1", "SELECT :b, :a", "SELECT @b, @a"] {
                let error = await #expect(throws: DriverError.self, "\(sql)") {
                    try await drain(readOnly.executeReadOnly(sql, parameters: [.int(1), .int(2)], timeout: .seconds(5)))
                }
                #expect(error?.detail == "The read-only connection binds only ? and ?NNN placeholders on SQLite.", "\(sql)")
            }
        }
    }

    @Test func aNumberedPlaceholderTakesTheValueAtItsNumber() async throws {
        try await withOpened { _, readOnly in
            let rows = try await drain(readOnly.executeReadOnly("SELECT ?2, ?1, ?2", parameters: [.int(1), .int(2)], timeout: .seconds(5)))

            #expect(rows == [[.int(2), .int(1), .int(2)]])
        }
    }

    /// `?2` alone makes two parameters, and the first would bind to nothing;
    /// a bare `?` among numbered ones cannot be told from such a gap.
    @Test func aNumberingWithAGapIsRefused() async throws {
        try await withOpened { _, readOnly in
            for sql in ["SELECT ?2", "SELECT ?1, ?3, ?2, ?5", "SELECT ?1, ?"] {
                let count = sql == "SELECT ?1, ?3, ?2, ?5" ? 5 : 2
                let parameters = (1...count).map { SQLParameter.int(Int64($0)) }
                let error = await #expect(throws: DriverError.self, "\(sql)") {
                    try await drain(readOnly.executeReadOnly(sql, parameters: parameters, timeout: .seconds(5)))
                }
                #expect(
                    error?.detail == "On SQLite, ?NNN placeholders must use every number from 1 to the highest, without a bare ?.",
                    "\(sql)"
                )
            }
        }
    }

    /// `hex` rather than `length`, which counts the characters of a text
    /// before its first NUL (https://www.sqlite.org/lang_corefunc.html#length).
    @Test func aTextKeepsAnEmbeddedNul() async throws {
        try await withOpened { _, readOnly in
            let rows = try await drain(readOnly.executeReadOnly(
                "SELECT hex(?1), ?1 = 'a' || char(0) || 'b'", parameters: [.text("a\u{0}b")], timeout: .seconds(5)
            ))

            #expect(rows == [[.text("610062"), .int(1)]])
        }
    }

    // MARK: A connection in read-only mode

    /// The driver opens it as for a session, so every statement comes
    /// through `execute`.
    @Test func aConnectionInTheModeRefusesEveryWrite() async throws {
        try await withOpened { main, _ in
            let path = try await drain(main.execute("SELECT file FROM pragma_database_list")).first?.first?.displayString
            var config = ConnectionConfig(driver: .sqlite, name: "mode", filePath: path)
            config.isReadOnly = true
            let session = try await SQLiteDriver().connect(config)
            #expect(try await drain(session.execute("SELECT id FROM t")) == [[.int(1)]])
            for sql in [
                "INSERT INTO t (id) VALUES (2)", "CREATE TABLE u (id int)", "SELECT 1; DELETE FROM t",
                "BEGIN; DELETE FROM t; COMMIT",
            ] {
                await #expect(throws: DriverError.self, "\(sql)") { try await drain(session.execute(sql)) }
            }
            // The app refuses to send this; the engine would take it, and
            // the next statement has the mode again.
            _ = try? await drain(session.execute("PRAGMA query_only = OFF"))
            await #expect(throws: DriverError.self) { try await drain(session.execute("DELETE FROM t")) }
            #expect(try await drain(main.execute("SELECT id FROM t")) == [[.int(1)]])
            await session.close()
        }
    }
}
