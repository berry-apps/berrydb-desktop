import BerryDriverKit
import BerryDriverTestKit
import CFreeTDS
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// Text outside ISO-8859-1 written through the driver and read back, on a
/// real SQL Server from `BERRYDB_TEST_SQLSERVER`.
///
/// The driver sets no client charset: `SQLServerRuntime.open` sets only the
/// user, the password and the application name. FreeTDS then uses its
/// default client charset, ISO-8859-1
/// (https://www.freetds.org/userguide/freetdsconf.html), while the driver
/// sends Swift strings as UTF-8 and decodes character columns as UTF-8. The
/// symptom this leads to expect is that the bytes stored or read back differ
/// from the text written. Each case logs the server charset
/// (`dbservcharset`) and the bytes the server stored, so the log tells a
/// client-side conversion from a server-side one. The client charset is not
/// logged: `sybdb.h` of FreeTDS 1.6.5 declares `dbgetcharset`, but the
/// Homebrew `libsybdb` does not export it (`nm -gU` lists `dbservcharset`
/// only), so a call to it does not link. The stored UTF-16LE of an
/// `NVARCHAR` value shows what the client sent instead: UTF-8 bytes read as
/// ISO-8859-1 arrive as one code unit per byte.
///
/// Each case is marked as a known issue: a case that stores and returns the
/// text intact fails with "known issue was not recorded", which says the
/// expectation was wrong for that case. Connecting and creating the table
/// stay outside the mark, so a connection error still fails the test.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("SQL Server Unicode through FreeTDS", .serialized, .enabled(if: TestServer.sqlServer != nil))
struct SQLServerUnicodeReproductionTests {
    static let sample = "Nguyễn Văn Ấn"

    enum Column: String, CaseIterable, Sendable, CustomStringConvertible {
        case nvarchar = "NVARCHAR(100)"
        /// A code page collation, not a UTF-8 one: `VARCHAR` then holds only
        /// the characters of code page 1252
        /// (https://learn.microsoft.com/en-us/sql/relational-databases/collations/collation-and-unicode-support).
        case varchar = "VARCHAR(100) COLLATE SQL_Latin1_General_CP1_CI_AS"

        var description: String { self == .nvarchar ? "nvarchar" : "varchar" }
    }

    enum Literal: String, CaseIterable, Sendable, CustomStringConvertible {
        /// What `SQLServerDialect.literal` renders for a text value, the
        /// form grid edits and imports send.
        case dialect
        /// The same literal with the `N` prefix that makes it Unicode
        /// (https://learn.microsoft.com/en-us/sql/t-sql/data-types/nchar-and-nvarchar-transact-sql).
        case nPrefixed

        var description: String { rawValue }

        func render(_ text: String) -> String {
            let rendered = SQLServerDialect().literal(.text(text))
            return self == .dialect ? rendered : "N" + rendered
        }
    }

    @Test(arguments: Column.allCases, Literal.allCases)
    func vietnameseTextRoundTrips(column: Column, literal: Literal) async throws {
        let connection = try await SQLServerRepro.connect()
        let serverCharset = dbservcharset(connection.handle.dbproc).map { String(cString: $0) } ?? "nil"
        print("SQLServerUnicodeReproductionTests \(column) \(literal): dbservcharset \(serverCharset)")
        var failure: (any Error)?
        do {
            _ = try await SQLServerRepro.run(connection, "CREATE TABLE #berry_unicode (v \(column.rawValue))")
            try await withKnownIssue("A text value outside ISO-8859-1 is converted on its way through FreeTDS") {
                try await Self.writeAndCompare(column: column, literal: literal, on: connection)
            } matching: { issue in
                issue.comments.contains { $0.rawValue.hasPrefix("symptom:") }
            }
        } catch {
            failure = error
        }
        await connection.close()
        if let failure { throw failure }
    }

    private static func writeAndCompare(column: Column, literal: Literal, on connection: SQLServerConnection) async throws {
        _ = try await SQLServerRepro.run(
            connection, "INSERT INTO #berry_unicode (v) VALUES (\(literal.render(sample)))"
        )
        let rows = try await SQLServerRepro.run(
            connection, "SELECT v, CAST(v AS VARBINARY(400)) FROM #berry_unicode"
        ).rows
        let readBack = rows.first?.first.map(SQLServerRepro.text(of:))
        guard case .bytes(let stored)? = rows.first?.last else {
            throw ConformanceFailure("stored bytes came back as \(String(describing: rows.first?.last))")
        }
        let storedHex = stored.map { String(format: "%02X", $0) }.joined()
        print("SQLServerUnicodeReproductionTests \(column) \(literal): read back \(readBack ?? "nil"), stored bytes \(storedHex)")

        if readBack != sample {
            Issue.record("symptom: read back \(readBack ?? "nil") instead of \(sample)")
        }
        // NVARCHAR stores UTF-16LE
        // (https://learn.microsoft.com/en-us/sql/relational-databases/collations/collation-and-unicode-support),
        // so the stored bytes say whether the server holds the text itself,
        // whatever the client makes of it on the way back. Code page 1252
        // has no encoding of this text, so a VARCHAR column is judged by
        // what is read back only.
        if column == .nvarchar, stored != Data(sample.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }) {
            Issue.record("symptom: stored bytes \(storedHex) are not the UTF-16LE of \(sample)")
        }
    }
}
