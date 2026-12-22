@testable import BerryCore
import BerryDriverKit
import Foundation
import Testing
@testable import BerryUI

/// What the grid, the designers and the imports say about a write that
/// failed after part of it was applied. The messages are resolved against
/// vi.lproj, since in English a missing entry reads the same as a present one.
@Suite("Write failure message")
struct WriteFailureMessageTests {
    private let refused = DriverError.queryFailed(message: "Duplicate column", code: nil)

    private func vietnamese() throws -> Bundle {
        let path = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj"))
        return try #require(Bundle(path: path))
    }

    private func partial(applied: [String], total: Int) -> PartialApplyError {
        PartialApplyError(
            applied: applied, total: total,
            failedAt: StatementFailure(index: applied.count, line: nil, error: refused)
        )
    }

    @Test func namesTheStatementsThatStayApplied() throws {
        let error = partial(applied: ["ALTER TABLE t\n  ADD a INT"], total: 3)

        let message = writeFailureMessage(error, bundle: try vietnamese())

        #expect(message.contains("ALTER TABLE t ADD a INT"))
        #expect(message.contains("1 trên 3"))
        #expect(message.contains("Duplicate column"))
    }

    /// The grid's status bar shows one line of the message, so the first
    /// line has to say that statements stay applied.
    @Test(arguments: ["en", "vi"])
    func saysOnTheFirstLineThatStatementsStay(language: String) throws {
        let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
        let message = writeFailureMessage(partial(applied: ["INSERT 1"], total: 3), bundle: try #require(Bundle(path: path)))

        let firstLine = try #require(message.components(separatedBy: "\n").first)
        #expect(firstLine.contains(language == "vi" ? "1 trên 3" : "1 of 3"))
        #expect(firstLine.contains("Duplicate column"))
    }

    /// The designers' sheets have a fixed height.
    @Test func shortensALongList() throws {
        let statements = (1...9).map { "ALTER TABLE t ADD c\($0) VARCHAR(\(String(repeating: "9", count: 400)))" }

        let lines = writeFailureMessage(partial(applied: statements, total: 10), bundle: try vietnamese())
            .components(separatedBy: "\n")

        #expect(lines.filter { $0.hasPrefix("ALTER TABLE") }.count == 5)
        #expect(lines.allSatisfy { $0.count < 200 })
        #expect(lines.last?.contains("4") == true)
    }

    @Test func translatesTheTransactionErrors() throws {
        let bundle = try vietnamese()
        let errors: [any Error] = [
            TransactionControlRefused(line: 3), TransactionEndedByServer(cause: refused),
            OpenTransactionLost(cause: refused), OpenTransactionRefusal.openedElsewhere,
            OpenTransactionRefusal.schemaChange, OpenTransactionRefusal.schemaChangeWithoutAutocommit,
            OpenTransactionRefusal.statementMayCommit(line: 3),
            OpenTransactionRefusal.statementMayCommitWithoutAutocommit(line: 3),
        ]
        for error in errors {
            #expect(writeFailureMessage(error, bundle: bundle) != writeFailureMessage(error))
        }
        #expect(writeFailureMessage(errors[1], bundle: bundle).contains("Duplicate column"))
        #expect(writeFailureMessage(errors[2], bundle: bundle).contains("Duplicate column"))
    }

    /// The banner of a designer on MySQL must not promise that a schema
    /// change waits for the commit.
    @Test func openTransactionNoteFollowsTheEngine() throws {
        let bundle = try vietnamese()
        let joins = openTransactionNote(.postgres, changesSchema: true, bundle: bundle)
        let refuses = openTransactionNote(.mysql, changesSchema: true, bundle: bundle)

        #expect(openTransactionNote(.mysql, changesSchema: false, bundle: bundle) == joins)
        #expect(refuses != joins)
        #expect(joins != openTransactionNote(.postgres, changesSchema: true))
        #expect(refuses != openTransactionNote(.mysql, changesSchema: true))
    }

    @Test func keepsTheServersOwnError() {
        #expect(writeFailureMessage(refused) == refused.localizedDescription)
    }

    @Test func importMessageCountsTheRowsThatStay() throws {
        let bundle = try vietnamese()
        let failure = CSVImporter.Failure(line: 102, lastLine: 201, message: "refused")

        let message = WorkspaceViewModel.importMessage(
            for: CSVImporter.Result(insertedRows: 100, failure: failure), bundle: bundle
        )

        for part in ["102", "201", "refused", "100"] { #expect(message.contains(part)) }
        #expect(message.contains("Nhập thất bại"))
    }

    @Test func importMessageNamesTheOneLineOfARolledBackImport() throws {
        let bundle = try vietnamese()
        let failure = CSVImporter.Failure(line: 5, message: "refused")

        let failed = WorkspaceViewModel.importMessage(
            for: CSVImporter.Result(insertedRows: 0, failure: failure), bundle: bundle
        )
        let succeeded = WorkspaceViewModel.importMessage(
            for: CSVImporter.Result(insertedRows: 7, failure: nil), bundle: bundle
        )

        #expect(failed == String(format: bundle.localizedString(forKey: "Import failed at line %lld: %@", value: nil, table: nil), 5, "refused"))
        #expect(succeeded.contains("7"))
    }
}
