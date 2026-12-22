import BerryDriverKit
import CFreeTDS
import Testing

@testable import BerryDriverSQLServer

/// The login record `SQLServerRuntime.open` hands to `dbopen`, without a
/// server. The library offers no way to read a charset back from a login
/// record, so these cases show that it is set and accepted; what it does to
/// text is judged by the bytes a server stores, in `SQLServerUnicodeTests`.
@Suite("SQL Server login record")
struct SQLServerLoginTests {
    /// Without it FreeTDS converts to and from ISO-8859-1
    /// (https://www.freetds.org/userguide/freetdsconf.html).
    @Test func setsUTF8ClientCharset() throws {
        var charsets: [String] = []
        let login = try SQLServerRuntime.makeLogin(username: "u", password: "p", appName: "a") { login, charset in
            charsets.append(charset)
            return cfreetds_dbsetlcharset(login, charset)
        }
        dbloginfree(login)
        #expect(charsets == ["UTF-8"])

        // The closure the app uses reaches the library and is accepted too.
        dbloginfree(try SQLServerRuntime.makeLogin(username: "u", password: "p", appName: "a"))
    }

    /// Connecting all the same would garble text without an error.
    @Test func refusedCharsetFailsTheConnection() {
        #expect(throws: DriverError.self) {
            _ = try SQLServerRuntime.makeLogin(username: "u", password: "p", appName: "a") { _, _ in FAIL }
        }
    }
}
