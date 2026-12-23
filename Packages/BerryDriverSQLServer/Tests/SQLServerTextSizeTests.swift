import BerryDriverKit
import CFreeTDS
import Testing

@testable import BerryDriverSQLServer

/// What is decided about the text size without a server.
@Suite("SQL Server text size")
struct SQLServerTextSizeTests {
    @Test(arguments: [
        "SET TEXTSIZE 4096", "set\ttextsize\n0", "SELECT 1; SET /* a */ -- b\nTEXTSIZE 10 SELECT 2",
        "SET -- a\r\nTEXTSIZE 10", "SET TEXTSIZE 2147483647; SET TEXTSIZE 10", "SET TEXTSIZE /* 2147483647 */ 10", "SET TEXTSIZE",
        "EXEC ('SET TEXTSIZE 10; SELECT v FROM t')",
        "sp_executesql N'SET -- a\nTEXTSIZE 10 SELECT v FROM t'", "SELECT 'it''s' /* a /* b */ ' */ SET TEXTSIZE 10", "SET TEXTSIZE 99999999999999999999",
    ])
    func aSmallerSizeIsFound(sql: String) {
        #expect(SQLServerTextSize.whole.isLowered(by: sql))
        #expect(SQLServerTextSize.isNamed(in: sql))
    }

    @Test(arguments: [
        "SET TEXTSIZE 2147483647", "SET TEXTSIZE -1 SELECT v FROM t", "SELECT [TextSize] FROM fonts",
        "UPDATE fonts SET [TEXTSIZE] = 10", "SET NOCOUNT ON -- TEXTSIZE 10", "SELECT 1", "SELECT * FROM t WHERE v LIKE '%textsize%'",
        "RESET TEXTSIZE 10", "SELECT * FROM t WHERE v LIKE N'%it''s; SET TEXTSIZE 10%'",
        "SELECT 1 -- SET TEXTSIZE 10", "/* a /* b */ SET TEXTSIZE 10 */ SELECT 1", "UPDATE t SET v = 'EXEC; SET TEXTSIZE 10'",
        "SET TEXTSIZE /* 10 */ 2147483647",
    ])
    func otherTextIsNot(sql: String) {
        #expect(!SQLServerTextSize.whole.isLowered(by: sql))
    }

    @Test func theOptionIsFoundInAnyCaseAndPlace() {
        for sql in ["textsize", "SET TextSize 10", "SELECT N'Ấn 👩'; SET TEXTSIZE 10", "TTEXTSIZE"] {
            #expect(SQLServerTextSize.isNamed(in: sql), "\(sql)")
        }
        for sql in ["", "TEXTSIZ", "TEXT SIZE", "SELECT N'textsiấe'"] {
            #expect(!SQLServerTextSize.isNamed(in: sql), "\(sql)")
        }
    }

    /// The batch ran before its result was refused, so running it again would
    /// repeat its changes.
    @Test func theErrorSaysThatChangesStand() throws {
        let message = try #require(DriverError.valuesMayBeCut.errorDescription)
        #expect(message.contains("Changes made by the same statements were not undone."))
    }

    /// DB-Library counts bytes after the conversion to UTF-8, up to three for
    /// each on the server, in a signed 32-bit number.
    @Test func theLongestValueStillHasALength() {
        #expect(Int(SQLServerTextSize.whole.bytes) * 3 <= Int(Int32.max))
    }

    @Test func aValueNearTheSizeMayBeCut() {
        let size = SQLServerTextSize(bytes: 100_000)
        for type in [SYBCHAR, SYBTEXT] {
            #expect(size.mayHaveCut(length: 50_000, type: Int32(type)))
            #expect(!size.mayHaveCut(length: 49_000, type: Int32(type)))
        }
        for type in [SYBBINARY, SYBIMAGE] {
            #expect(size.mayHaveCut(length: 100_000, type: Int32(type)))
            #expect(!size.mayHaveCut(length: 99_000, type: Int32(type)))
        }
        // A CLR type, which the size does not apply to.
        #expect(!size.mayHaveCut(length: 1_000_000, type: 240))
    }
}
