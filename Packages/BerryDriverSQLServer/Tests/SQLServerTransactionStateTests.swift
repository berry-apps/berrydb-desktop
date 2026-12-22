import BerryDriverKit
import Testing

@testable import BerryDriverSQLServer

/// How the answer to `SELECT @@TRANCOUNT` reads, without a server.
/// `SQLServerConnectionTurnTests` asks a real one.
@Suite("SQL Server transaction state")
struct SQLServerTransactionStateTests {
    @Test func countReadsAsNoneOrOpen() {
        #expect(SQLServerConnection.transactionState(fromTrancount: [[.int(0)]]) == .none)
        #expect(SQLServerConnection.transactionState(fromTrancount: [[.int(1)]]) == .open)
        #expect(SQLServerConnection.transactionState(fromTrancount: [[.int(2)]]) == .open)
    }

    /// With SHOWPLAN_XML on the server answers with the plan of the
    /// statement, with SHOWPLAN_ALL with a row of plan columns, and with
    /// FMTONLY with no row at all. None of them says that no transaction is
    /// open.
    @Test(arguments: [
        [], [[]], [[.null]], [[.text("<ShowPlanXML/>")]], [[.text("SELECT @@TRANCOUNT"), .int(1), .int(1)]],
        [[.int(1), .int(1)]],
    ] as [[[BerryValue]]])
    func anythingElseReadsAsUnknown(_ rows: [[BerryValue]]) {
        #expect(SQLServerConnection.transactionState(fromTrancount: rows) == .unknown)
    }
}
