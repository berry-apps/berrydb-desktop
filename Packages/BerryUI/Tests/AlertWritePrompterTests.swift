import AppKit
import BerryCore
import BerryDriverKit
import Foundation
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

    @Test func highPrivilegeGrantNamesTheRoles() {
        let message = AlertWritePrompter.message(for: .highPrivilegeGrant(["sysadmin", "setupadmin"]))
        #expect(message.contains("sysadmin, setupadmin"))
        #expect(message.contains("PRODUCTION"))
    }

    /// The buttons as the question adds them.
    @MainActor
    private func question(approval: String) -> NSAlert {
        let alert = NSAlert()
        alert.addButton(withTitle: approval)
        alert.addButton(withTitle: L("Cancel")).keyEquivalent = "\u{1b}"
        AlertWritePrompter.setReturn(of: alert, approval: approval)
        return alert
    }

    @MainActor
    @Test func returnAndEscapeKeepTheRowsOfATable() {
        let replacing = question(approval: L("Replace Rows"))
        #expect(replacing.buttons.map(\.keyEquivalent) == ["", "\r"])
        #expect(replacing.buttons[0].hasDestructiveAction)
        let added: [NSButton] = replacing.window.contentView?.subviews.compactMap { $0 as? NSButton } ?? []
        let escape = added.first { $0.keyEquivalent == "\u{1b}" }
        #expect(escape?.target === replacing.buttons[1])

        let adding = question(approval: L("Import"))
        #expect(adding.buttons.map(\.keyEquivalent) == ["\r", "\u{1b}"])
    }

    @Test func dialogStringsHaveAVietnameseEntry() throws {
        let path = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        for key in [
            "Type “%@” to confirm.",
            "This drops a constraint, or a column with the data in it.",
            "This ends another database session.",
            "This drops a database account.",
            "Statement not recognized as a read on a PRODUCTION connection.",
            "Run %lld statements on a PRODUCTION connection?",
            "Run a script on a PRODUCTION connection?",
            "Import rows on a PRODUCTION connection?",
            "…and %lld more",
            "Show All %lld Statements",
            "Connection “%@”, database “%@”",
            "Connection “%@”",
            "locking read", "column or constraint drop", "schema change", "privilege change", "account drop",
            "session termination", "server-side effect", "procedure or block", "unrecognized statement",
            "Drops a column or constraint", "Ends another session", "Drops a database account",
            "Not recognized as a read on a production database",
            "Contains %lld statements for a production database",
            "Runs %@ on a production database",
            "Grants %@ on a production server",
            "Grant %@ on a PRODUCTION connection? It reaches the whole server, not only one database.",
            "High privilege: %@. It reaches the whole server, not only one database.",
            "Privileges on a database (optional)", "Server roles (optional)", "Server role", "Privilege", "Add grant",
            "Imports rows into %@ on a production database",
        ] {
            let missing = "\u{0}missing"
            #expect(bundle.localizedString(forKey: key, value: missing, table: nil) != missing, "vi.lproj has no entry for \(key)")
        }
    }
}
