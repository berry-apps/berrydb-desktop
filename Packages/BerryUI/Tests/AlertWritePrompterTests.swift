import BerryCore
import BerryDriverKit
import Testing

@testable import BerryUI

@Suite("AlertWritePrompter")
struct AlertWritePrompterTests {
    @Test func effectSummaryCountsStatementsByEffect() {
        let operations = [
            "INSERT INTO t VALUES (1)", "INSERT INTO t VALUES (2)", "DELETE FROM t WHERE id = 1",
            "SELECT 1", "DROP TABLE u", "BEGIN",
        ].flatMap { DangerGuard.classify($0, driver: .postgres) }

        #expect(AlertWritePrompter.effectSummary(operations) == "2 × INSERT, 1 × DELETE, 1 × DROP")
    }

    @Test func effectSummaryIsNilWhenNothingChanges() {
        let reads = DangerGuard.classify("SELECT 1", driver: .postgres)

        #expect(AlertWritePrompter.effectSummary(reads) == nil)
        #expect(AlertWritePrompter.effectSummary([]) == nil)
    }
}
