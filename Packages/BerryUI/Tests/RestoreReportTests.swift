@testable import BerryCore
import BerryDriverKit
import Foundation
import Testing
@testable import BerryUI

/// What the restore sheet says about how far a script came.
@Suite("Report of a restore")
struct RestoreReportTests {
    private func report(_ change: (inout SQLScriptRunner.Report) -> Void) -> SQLScriptRunner.Report {
        var report = SQLScriptRunner.Report()
        report.succeeded = 12
        change(&report)
        return report
    }

    private let failure = SQLScriptRunner.Failure(line: 40, error: DriverError.queryFailed(message: "no such table: b", code: nil))

    @Test func theHeadlineSaysWhereItStoppedAndWhatStays() throws {
        let english = try ExternalToolFixture.english()
        func headline(_ change: (inout SQLScriptRunner.Report) -> Void) -> String {
            RestoreDumpSheet.headline(of: report(change), bundle: english)
        }
        #expect(headline { $0.kept = 12 } == "Restore completed successfully: 12 statement(s) executed.")
        #expect(headline { $0.stoppedBy = failure; $0.failed = 1; $0.isAtomic = true }
            == "The restore stopped at line 40, after 12 statement(s). Nothing of it stays in the database.")
        #expect(headline { $0.stoppedBy = failure; $0.failed = 1; $0.kept = 12 }
            == "The restore stopped at line 40, after 12 statement(s). Statements that stay applied: 12.")
        #expect(headline { $0.failed = 3; $0.kept = 12 }
            == "The restore reached the end of the file: 12 statement(s) ran, 3 failed. Statements that stay applied: 12.")
        #expect(headline { $0.transactionError = DriverError.notConnected; $0.kept = nil }
            == "The restore did not finish. It ran 12 statement(s). It is not known what of it was saved.")
    }

    /// After a drop the person has to know from where to go on.
    @Test(arguments: [DriverError.writeOutcomeUnknown, .notSent(.connectionDown)])
    func aLostConnectionNamesTheLastConfirmedStatement(error: DriverError) throws {
        let english = try ExternalToolFixture.english()
        let lost = SQLScriptRunner.Failure(line: 40, error: error)
        let stopped = report { $0.stoppedBy = lost; $0.failed = 1; $0.kept = 12; $0.lastLine = 37 }
        let note = "The connection was lost, and the rest of the file was not run. "
            + "The last statement that the server confirmed starts at line 37."
        #expect(ImportSQLSheet.lostConnectionNote(stopped, bundle: english) == note)
        #expect(RestoreDumpSheet.headline(of: stopped, bundle: english)
            == "The restore stopped at line 40, after 12 statement(s). \(note) Statements that stay applied: 12.")
        let atOnce = report { $0.stoppedBy = lost; $0.failed = 1; $0.succeeded = 0 }
        #expect(ImportSQLSheet.lostConnectionNote(atOnce, bundle: english)
            == "The connection was lost before the server confirmed a statement, and the rest of the file was not run.")
        #expect(ImportSQLSheet.lostConnectionNote(report { $0.stoppedBy = failure }, bundle: english) == nil)
    }

    @Test func theLogNamesTheLineOfEachFailure() throws {
        let english = try ExternalToolFixture.english()
        #expect(RestoreDumpSheet.log(of: report { _ in }, bundle: english) == nil)
        let log = try #require(RestoreDumpSheet.log(of: report {
            $0.failed = 5
            $0.failures = [failure]
            $0.readError = SQLStreamError.unfinishedStatement(lineNumber: 90)
        }, bundle: english))
        let lines = log.components(separatedBy: "\n")
        #expect(lines.count == 3)
        #expect(lines[0].hasPrefix("Line 40: ") && lines[0].contains("no such table: b"))
        #expect(lines[1] == "[4 more lines not shown]")
        #expect(lines[2].hasPrefix("Line 90: "))
    }

    /// The list is cut at a number of failures, the one that ended the run
    /// is what the user has to look at.
    @Test func theLogNamesTheFailureThatEndedALongRun() throws {
        let log = try #require(RestoreDumpSheet.log(of: report {
            $0.failed = 5
            $0.failures = [failure]
            $0.stoppedBy = SQLScriptRunner.Failure(line: 77, error: DriverError.queryFailed(message: "disk full", code: nil))
        }, bundle: try ExternalToolFixture.english()))
        let lines = log.components(separatedBy: "\n")
        try #require(lines.count == 3)
        #expect(lines[1] == "[3 more lines not shown]")
        #expect(lines[2].hasPrefix("Line 77: ") && lines[2].contains("disk full"))
    }

    @Test func whyAFileCannotBeReadIsTranslated() throws {
        let path = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj"))
        let vietnamese = try #require(Bundle(path: path)), english = try ExternalToolFixture.english()
        for error in [
            SQLStreamError.unfinishedStatement(lineNumber: 90), .unmarkedBody(lineNumber: 90), .batchCount("5", lineNumber: 90),
            .batchSeparatorLine(lineNumber: 90), .batchTooLong(lineNumber: 90), .damagedBackup(lineNumber: 90),
        ] {
            #expect(ImportSQLSheet.scriptFailureMessage(error, bundle: english) == error.localizedDescription)
            let text = ImportSQLSheet.scriptFailureMessage(error, bundle: vietnamese)
            #expect(text.hasPrefix("Dòng 90: "), "\(text)")
        }
    }

    @Test func aRefusedBackupSaysThatNothingRan() throws {
        let english = try ExternalToolFixture.english()
        for error in [BackupFileError.incomplete, .damaged, .unknownFormat, .otherEngine(.mysql)] {
            #expect(RestoreDumpSheet.failureMessage(error, bundle: english).hasSuffix("Nothing was run."))
        }
    }
}
