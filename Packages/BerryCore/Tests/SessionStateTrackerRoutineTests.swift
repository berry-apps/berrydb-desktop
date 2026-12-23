import BerryDriverKit
import Testing

@testable import BerryCore

/// A routine reaches the server as one text, and what stands in its body
/// does not run when it is created.
@Suite("Session state after a routine is created")
struct SessionStateTrackerRoutineTests {
    @Test(arguments: [
        ("CREATE PROCEDURE p() BEGIN START TRANSACTION; DELETE FROM b; ROLLBACK; END", DriverID.mysql),
        ("CREATE PROCEDURE p() BEGIN SET @a = 1; COMMIT; END", .mysql),
        ("CREATE TRIGGER t AFTER INSERT ON a BEGIN DELETE FROM b; SELECT 1; END;", .sqlite),
        ("CREATE FUNCTION f() RETURNS int BEGIN ATOMIC SELECT 1; SELECT 2; END", .postgres),
    ])
    func theBodyLeavesNothingBehind(sql: String, driver: DriverID) {
        #expect(SessionStateTracker.effects(of: sql, driver: driver).isEmpty)
    }

    @Test func aScriptIsStillReadStatementByStatement() {
        #expect(SessionStateTracker.effects(of: "BEGIN; DELETE FROM b; ROLLBACK;", driver: .postgres)
            == [.beginsTransaction, .endsTransaction, .undoesChanges])
    }
}
