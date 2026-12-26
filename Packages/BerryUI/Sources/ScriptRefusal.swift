import BerryCore
import BerryDriverKit
import Foundation

/// Why the text of an editor was not run: where a statement in it ends cannot
/// be told, or it holds a command that only a command line client runs.
struct ScriptRefusal: LocalizedError {
    let reason: SQLStreamError
    let driver: DriverID?

    /// Writes line 1234 as `1234`: `1,234` or `1.234` is no line number.
    private static let plainNumbers = Locale(identifier: "en_US_POSIX")

    var errorDescription: String? { text() }

    /// The line `text` names.
    var lineNumber: Int? {
        switch reason {
        case .copyFromStandardInput(let line), .psqlCommand(_, let line), .delimiterWithoutString(let line),
             .delimiterWithBackslash(let line), .delimiterInsideStatement(let line), .unfinishedStatement(let line),
             .unmarkedBody(let line), .batchCount(_, let line), .batchSeparatorLine(let line), .batchTooLong(let line),
             .damagedBackup(let line):
            line
        case .invalidEncoding:
            nil
        }
    }

    /// What to change in the text, in the app's language. `SQLStreamError`
    /// itself speaks of a file, and in English only.
    func text(bundle: Bundle = berryModuleBundle) -> String {
        switch reason {
        case .unmarkedBody(let line):
            unmarkedBodyText(line: line, bundle: bundle)
        case .delimiterWithoutString(let line):
            String(
                localized: "Nothing was run. Line \(line): DELIMITER needs the new delimiter after it, for example DELIMITER //.",
                bundle: bundle, locale: Self.plainNumbers
            )
        case .delimiterWithBackslash(let line):
            String(
                localized: "Nothing was run. Line \(line): a delimiter cannot hold a backslash. Use another one, for example DELIMITER //.",
                bundle: bundle, locale: Self.plainNumbers
            )
        case .delimiterInsideStatement(let line):
            String(
                localized: "Nothing was run. Line \(line): the statement before this DELIMITER line has no end. Put the current delimiter after it.",
                bundle: bundle, locale: Self.plainNumbers
            )
        case .batchCount(let count, let line):
            String(
                localized: "Nothing was run. Line \(line): GO \(count) cannot be run. A batch can be repeated up to 10,000 times, and all its rounds together can have at most 1,000,000 statements.",
                bundle: bundle, locale: Self.plainNumbers
            )
        case .batchSeparatorLine(let line):
            String(
                localized: "Nothing was run. Line \(line): GO has to stand on a line of its own. Remove what follows it, or move it to the next line.",
                bundle: bundle, locale: Self.plainNumbers
            )
        case .copyFromStandardInput(let line):
            String(
                localized: "Nothing was run. Line \(line): COPY … FROM stdin takes its rows from a command line client. Use INSERT here, or run the script with psql.",
                bundle: bundle, locale: Self.plainNumbers
            )
        case .psqlCommand(let name, let line):
            String(
                localized: "Nothing was run. Line \(line): \\\(name) is a psql command, not SQL. Remove the line, or run the script with psql.",
                bundle: bundle, locale: Self.plainNumbers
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
                localized: "Nothing was run. Line \(line): the body of this routine or trigger holds semicolons, so its end cannot be found. Put the line DELIMITER // before it, // after its last END, and the line DELIMITER ; after that.",
                bundle: bundle, locale: Self.plainNumbers
            )
        case .postgres:
            String(
                localized: "Nothing was run. Line \(line): PostgreSQL has no routine or trigger written like this. Put the body of a function between $$ and $$, and let the trigger execute that function.",
                bundle: bundle, locale: Self.plainNumbers
            )
        default:
            String(
                localized: "Nothing was run. Line \(line): this database has no routine written like this, and parts of its body could run as statements of their own. Connect to the database it was written for, or select and run its statements yourself.",
                bundle: bundle, locale: Self.plainNumbers
            )
        }
    }
}
