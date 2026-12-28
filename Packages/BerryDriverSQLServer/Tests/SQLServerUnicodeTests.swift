import BerryDriverKit
import BerryDriverTestKit
import CFreeTDS
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// Text outside ISO-8859-1 written through the driver and read back, on a
/// real SQL Server from `BERRYDB_TEST_SQLSERVER`. Each case judges the bytes
/// the server stores, not only the text read back: a conversion on the way in
/// that the way out undoes reads back intact while any other client reads
/// different text.
///
/// Regression cover for two faults, both observed against the SQL Server of
/// `Tests/docker/compose.yml`:
/// - FreeTDS converted to and from its default client charset, ISO-8859-1
///   (https://www.freetds.org/userguide/freetdsconf.html), while the driver
///   sends and decodes UTF-8. Each byte of a UTF-8 sequence reached an
///   `NVARCHAR` column as its own UTF-16 code unit, such as U+0085 and
///   U+0083 for bytes of "ễ" and "ă". `SQLServerRuntime.open` now sets the
///   client charset to UTF-8.
/// - `SQLServerDialect` rendered a text literal without the `N` prefix, so
///   the server typed it in the code page of the database's collation and
///   stored "?" for both letters
///   (https://learn.microsoft.com/en-us/sql/t-sql/data-types/nchar-and-nvarchar-transact-sql).
///
/// The server charset (`dbservcharset`) is logged with the stored bytes. The
/// client charset is not: `sybdb.h` of FreeTDS 1.6.5 declares
/// `dbgetcharset`, but the Homebrew `libsybdb` does not export it
/// (`nm -gU` lists `dbservcharset` only), so a call to it does not link.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("SQL Server Unicode through FreeTDS", .serialized, .enabled(if: TestServer.sqlServer != nil))
struct SQLServerUnicodeTests {
    static let sample = "Nguyễn Văn Ấn"

    /// `NVARCHAR` stores UTF-16LE
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/collations/collation-and-unicode-support).
    static func utf16LE(_ text: String) -> Data {
        Data(text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
    }

    /// The client charset alone: the literal is written by hand with the `N`
    /// prefix, so the server keeps it as Unicode whatever the dialect renders.
    @Test func vietnameseTextIsStoredAsWritten() async throws {
        try await Self.expectStored(literal: "N'\(Self.sample)'", column: "NVARCHAR(100)", as: Self.utf16LE(Self.sample))
    }

    /// The literal grid edits, CSV imports and SQL exports write, through
    /// `any SQLDialect` as those callers hold it.
    @Test func dialectTextLiteralIsStoredAsWritten() async throws {
        let literal = SQLServerDriver.dialect.literal(.text(Self.sample))
        try await Self.expectStored(literal: literal, column: "NVARCHAR(100)", as: Self.utf16LE(Self.sample))
    }

    /// A constant loses a backslash in front of a line break, and the break
    /// unless it is a carriage return alone
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/sql-server-utilities-statements-backslash).
    @Test(arguments: [
        "a\\\nb", "a\\\r\nb", "a\\\\\\\nb", "a\\\nb\\\r\nc", "\\\n\\\n", "a\\\n'b", "Ấn\\\nb", "a\\\rb", "a\\\r\r\nb", "a\\",
    ])
    func backslashBeforeALineBreakIsStored(text: String) async throws {
        let stored = Self.utf16LE(text)
        for literal in [SQLServerDriver.dialect.literal(.text(text)), SQLQuoting.unicode(text)] {
            try await Self.expectStored(literal: literal, column: "NVARCHAR(100)", as: stored, readBack: text)
        }
        // A constant inside a statement that is itself one.
        let connection = try await SQLServerRepro.connect()
        let inner = "SELECT CAST(\(SQLQuoting.unicode(text)) AS VARBINARY(400))"
        var failure: (any Error)?
        do {
            let rows = try await SQLServerRepro.run(connection, "EXEC sys.sp_executesql \(SQLQuoting.unicode(inner))").rows
            #expect(rows.first?.first == .bytes(stored))
        } catch {
            failure = error
        }
        await connection.close()
        if let failure { throw failure }
    }

    /// A `VARCHAR` column holds the code page of its collation, which FreeTDS
    /// converts to and from the client charset. Code page 1252 has "é" at
    /// 0xE9 and "€" at 0x80
    /// (https://learn.microsoft.com/en-us/windows/win32/intl/code-page-1252);
    /// read through ISO-8859-1, "€" has no mapping and "é" would arrive as a
    /// byte that is not UTF-8. The collation is named on the column so the
    /// case does not depend on the database's default.
    @Test func codePageTextReadsBackAsWritten() async throws {
        try await Self.expectStored(
            literal: SQLServerDriver.dialect.literal(.text("café €")),
            column: "VARCHAR(100) COLLATE SQL_Latin1_General_CP1_CI_AS",
            as: Data([0x63, 0x61, 0x66, 0xE9, 0x20, 0x80]),
            readBack: "café €"
        )
    }

    /// `CREATE LOGIN` and `ALTER LOGIN` take the password as the dialect's
    /// string literal. Signing in with the altered password checks both that
    /// the server accepts the `N` form in that position and that the
    /// password it stored is the one written, characters outside code page
    /// 1252 included.
    @Test func loginPasswordOutsideCodePageSignsIn() async throws {
        let dialect = SQLServerDriver.dialect
        // Logins are server-wide, so a fixed name would collide with a
        // concurrent run against the same server.
        let login = "berry_unicode_\(UUID().uuidString.prefix(8))"
        let first = "Mật khẩu'Ab1x", second = "Ấn định'Cd2y"
        let admin = try await SQLServerRepro.connect()
        var user: SQLServerConnection?
        var failure: (any Error)?
        do {
            _ = try await SQLServerRepro.run(admin, try #require(dialect.createUserSQL(username: login, password: first, host: nil)))
            _ = try await SQLServerRepro.run(admin, try #require(dialect.alterUserPasswordSQL(username: login, password: second, host: nil)))

            let server = try #require(TestServer.sqlServer)
            let connection = try await SQLServerConnection(config: ConnectionConfig(
                driver: .sqlserver, name: "unicode-login", host: server.host, port: server.port,
                username: login, password: second
            ))
            user = connection
            let name = try await SQLServerRepro.run(connection, "SELECT SUSER_NAME()").rows.first?.first
            #expect(name == .text(login))
        } catch {
            failure = error
        }
        // A login that is logged in cannot be dropped
        // (https://learn.microsoft.com/en-us/sql/t-sql/statements/drop-login-transact-sql).
        // The login's connection closes first, but the server can still hold
        // the session for a moment after the client closes it, so the drop
        // is retried. A login left behind fails the test, since the name is
        // unique and no later run removes it.
        await user?.close()
        if let drop = dialect.dropUserSQL(username: login, host: nil) {
            var dropError: (any Error)?
            for attempt in 0..<5 {
                if attempt > 0 { try? await Task.sleep(for: .milliseconds(200)) }
                do {
                    _ = try await SQLServerRepro.run(admin, drop)
                    dropError = nil
                    break
                } catch {
                    dropError = error
                }
            }
            if failure == nil { failure = dropError }
        }
        await admin.close()
        if let failure { throw failure }
    }

    /// Writes `literal` into a temporary table with one column of `column`
    /// type, then expects the server to store `expected` and the driver to
    /// read back `readBack`.
    static func expectStored(
        literal: String, column: String, as expected: Data, readBack: String = SQLServerUnicodeTests.sample
    ) async throws {
        let connection = try await SQLServerRepro.connect()
        let serverCharset = dbservcharset(connection.handle.dbproc).map { String(cString: $0) } ?? "nil"
        var failure: (any Error)?
        do {
            _ = try await SQLServerRepro.run(connection, "CREATE TABLE #berry_unicode (v \(column))")
            _ = try await SQLServerRepro.run(connection, "INSERT INTO #berry_unicode (v) VALUES (\(literal))")
            let rows = try await SQLServerRepro.run(
                connection, "SELECT v, CAST(v AS VARBINARY(400)) FROM #berry_unicode"
            ).rows
            let text = rows.first?.first.map(SQLServerRepro.text(of:))
            guard case .bytes(let stored)? = rows.first?.last else {
                throw ConformanceFailure("stored bytes came back as \(String(describing: rows.first?.last))")
            }
            let storedHex = stored.map { String(format: "%02X", $0) }.joined()
            print("SQLServerUnicodeTests: dbservcharset \(serverCharset), \(column): read back \(text ?? "nil"), stored bytes \(storedHex)")
            #expect(stored == expected)
            #expect(text == readBack)
        } catch {
            failure = error
        }
        await connection.close()
        if let failure { throw failure }
    }
}
