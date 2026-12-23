import BerryCore
import BerryDriverKit
import Foundation

/// Why the text of an editor was not run: where a statement in it ends cannot
/// be told, or it holds a command that only a command line client runs.
struct ScriptRefusal: LocalizedError {
    let reason: SQLStreamError
    let driver: DriverID?

    var errorDescription: String? { text() }

    /// What to change in the text, in the app's language. `SQLStreamError`
    /// itself speaks of a file, and in English only.
    func text(bundle: Bundle = berryModuleBundle) -> String {
        switch reason {
        case .unmarkedBody(let line):
            unmarkedBodyText(line: line, bundle: bundle)
        case .delimiterWithoutString(let line):
            String(
                localized: "Nothing was run. Line \(line): DELIMITER needs the new delimiter after it, for example DELIMITER //.",
                bundle: bundle
            )
        case .delimiterWithBackslash(let line):
            String(
                localized: "Nothing was run. Line \(line): a delimiter cannot hold a backslash. Use another one, for example DELIMITER //.",
                bundle: bundle
            )
        case .delimiterInsideStatement(let line):
            String(
                localized: "Nothing was run. Line \(line): the statement before this DELIMITER line has no end. Put the current delimiter after it.",
                bundle: bundle
            )
        case .batchCount(let count, let line):
            String(
                localized: "Nothing was run. Line \(line): GO \(count) runs a batch more than once or not at all, which the editor does not do. Write GO alone, and repeat the batch where needed.",
                bundle: bundle
            )
        case .batchSeparatorLine(let line):
            String(
                localized: "Nothing was run. Line \(line): GO has to stand on a line of its own. Move what follows it to the next line.",
                bundle: bundle
            )
        case .copyFromStandardInput(let line):
            String(
                localized: "Nothing was run. Line \(line): COPY … FROM stdin takes its rows from a command line client. Use INSERT here, or run the script with psql.",
                bundle: bundle
            )
        case .psqlCommand(let name, let line):
            String(
                localized: "Nothing was run. Line \(line): \\\(name) is a command of psql, not SQL. Remove the line, or run the script with psql.",
                bundle: bundle
            )
        case .invalidEncoding, .unfinishedStatement, .batchTooLong, .damagedBackup:
            // Only a file that is read in parts ends in these.
            reason.localizedDescription
        }
    }

    private func unmarkedBodyText(line: Int, bundle: Bundle) -> String {
        switch driver {
        case .mysql:
            String(
                localized: "Nothing was run. Line \(line): it is not marked where the body of this routine or trigger ends. Put the line DELIMITER // before it, // after its END, and the line DELIMITER ; after that.",
                bundle: bundle
            )
        case .postgres:
            String(
                localized: "Nothing was run. Line \(line): PostgreSQL has no routine or trigger written like this. Put the body of a function between $$ and $$, and let the trigger execute that function.",
                bundle: bundle
            )
        default:
            String(
                localized: "Nothing was run. Line \(line): this database has no routine written like this, and parts of its body could run as statements of their own.",
                bundle: bundle
            )
        }
    }
}
