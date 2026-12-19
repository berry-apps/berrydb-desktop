import BerryDriverKit
import BerryDriverTestKit
import CFreeTDS
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// Text outside ISO-8859-1 written through the driver into an `NVARCHAR`
/// column and read back, on a real SQL Server from `BERRYDB_TEST_SQLSERVER`.
///
/// The driver sets no client charset: `SQLServerRuntime.open` sets only the
/// user, the password and the application name. FreeTDS then uses its
/// default client charset, ISO-8859-1
/// (https://www.freetds.org/userguide/freetdsconf.html), while the driver
/// sends Swift strings as UTF-8 and decodes character columns as UTF-8.
/// Observed against the SQL Server of `Tests/docker/compose.yml`: the text
/// reads back intact, because the conversion back undoes the conversion
/// on the way in, but the server stores one UTF-16 code unit for each UTF-8
/// byte, so any other client reads different text. The case therefore
/// judges the stored bytes, and logs the server charset (`dbservcharset`)
/// with them. The client charset is not logged: `sybdb.h` of FreeTDS 1.6.5
/// declares `dbgetcharset`, but the Homebrew `libsybdb` does not export it
/// (`nm -gU` lists `dbservcharset` only), so a call to it does not link.
///
/// The literal carries the `N` prefix, so the server keeps it as Unicode
/// whatever the database collation is; the literal the app renders today
/// has no prefix, which `SQL Server text literals` covers on its own. A
/// `VARCHAR` column is not tested: with the default collation of the test
/// server, SQL_Latin1_General_CP1_CI_AS, it holds only the characters of
/// code page 1252, which has none of the Vietnamese letters below
/// (https://learn.microsoft.com/en-us/sql/relational-databases/collations/collation-and-unicode-support),
/// so it would lose them whatever the driver does.
///
/// The stored-bytes check is marked as a known issue: once the client
/// charset is fixed it fails with "known issue was not recorded". Connecting
/// and creating the table stay outside the mark, so a connection error
/// still fails the test.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("SQL Server Unicode through FreeTDS", .serialized, .enabled(if: TestServer.sqlServer != nil))
struct SQLServerUnicodeReproductionTests {
    static let sample = "Nguyễn Văn Ấn"

    @Test func vietnameseTextIsStoredAsWritten() async throws {
        let connection = try await SQLServerRepro.connect()
        let serverCharset = dbservcharset(connection.handle.dbproc).map { String(cString: $0) } ?? "nil"
        print("SQLServerUnicodeReproductionTests: dbservcharset \(serverCharset)")
        var failure: (any Error)?
        do {
            _ = try await SQLServerRepro.run(connection, "CREATE TABLE #berry_unicode (v NVARCHAR(100))")
            let literal = "N" + SQLServerDialect().literal(.text(Self.sample))
            _ = try await SQLServerRepro.run(connection, "INSERT INTO #berry_unicode (v) VALUES (\(literal))")
            let rows = try await SQLServerRepro.run(
                connection, "SELECT v, CAST(v AS VARBINARY(400)) FROM #berry_unicode"
            ).rows
            let readBack = rows.first?.first.map(SQLServerRepro.text(of:))
            guard case .bytes(let stored)? = rows.first?.last else {
                throw ConformanceFailure("stored bytes came back as \(String(describing: rows.first?.last))")
            }
            let storedHex = stored.map { String(format: "%02X", $0) }.joined()
            print("SQLServerUnicodeReproductionTests: read back \(readBack ?? "nil"), stored bytes \(storedHex)")
            #expect(readBack == Self.sample)

            // NVARCHAR stores UTF-16LE
            // (https://learn.microsoft.com/en-us/sql/relational-databases/collations/collation-and-unicode-support).
            let expected = Data(Self.sample.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
            withKnownIssue("A text value outside ISO-8859-1 is converted on its way through FreeTDS") {
                if stored != expected {
                    Issue.record(Comment(rawValue: "symptom: stored bytes \(storedHex) are not the UTF-16LE of \(Self.sample)"))
                }
            } matching: { issue in
                issue.comments.contains { $0.rawValue.hasPrefix("symptom:") }
            }
        } catch {
            failure = error
        }
        await connection.close()
        if let failure { throw failure }
    }
}

/// The text literal `SQLServerDialect` renders, which grid edits and CSV
/// imports send. T-SQL types a literal without the `N` prefix as non-Unicode
/// text in the database's code page, so characters outside that code page
/// are replaced before they reach an `NVARCHAR` column
/// (https://learn.microsoft.com/en-us/sql/t-sql/data-types/nchar-and-nvarchar-transact-sql).
/// Observed against the SQL Server of `Tests/docker/compose.yml`, whose
/// default collation uses code page 1252: written through FreeTDS as above,
/// "ễ" and "ă" arrive as their UTF-8 bytes, and with the prefix the server
/// stored the bytes 0x85 and 0x83 among them as the code units U+0085 and
/// U+0083; without it, both were stored as "?". Marked as a known issue:
/// once the dialect writes the prefix, the test fails with "known issue was
/// not recorded".
@Suite("SQL Server text literals")
struct SQLServerTextLiteralTests {
    @Test func textLiteralIsUnicode() {
        let literal = SQLServerDialect().literal(.text("Văn"))
        withKnownIssue("SQLServerDialect renders a text literal without the N prefix") {
            #expect(literal.hasPrefix("N'"), "symptom: \(literal)")
        }
    }
}
