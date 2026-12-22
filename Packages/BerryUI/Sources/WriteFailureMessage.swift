import BerryCore
import Foundation

/// Applied statements listed in a message; a longer list ends in a count.
private let listedStatements = 5
/// Characters of each one shown.
private let listedStatementLength = 160

/// The message for a write that failed: the grid's edits, a designer or an
/// import. BerryCore's errors about the transaction around the statements are
/// written here because its text is not translated; any other error keeps its
/// own description. `bundle` holds the translations; tests pass a single
/// language's.
func writeFailureMessage(_ error: any Error, bundle: Bundle = berryModuleBundle) -> String {
    switch error {
    case let partial as PartialApplyError:
        var applied = partial.applied.prefix(listedStatements).map { statement in
            let line = statement.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return line.count > listedStatementLength ? line.prefix(listedStatementLength) + "…" : line
        }
        let omitted = partial.applied.count - applied.count
        if omitted > 0 { applied.append(String(localized: "[\(omitted) more lines not shown]", bundle: bundle)) }
        let list = applied.joined(separator: "\n")
        let reason = writeFailureMessage(partial.failedAt.error, bundle: bundle)
        // The count comes first: the grid's status bar shows one line.
        return String(
            localized: "\(partial.applied.count) of \(partial.total) statements were applied and stay in the database. The next one failed: \(reason)\nApplied:\n\(list)",
            bundle: bundle
        )
    case is TransactionControlRefused:
        // Only a script holds such a statement, so this names the sheet's
        // toggle as it is labelled.
        let wrap = String(localized: "Wrap in single transaction", bundle: bundle)
        return String(
            localized: "The statement opens or ends a transaction, so it cannot run inside the one that wraps the import. Turn off \"\(wrap)\" to import this script.",
            bundle: bundle
        )
    case let ended as TransactionEndedByServer:
        return String(
            localized: "The error ended the transaction, so the rest was not run: \(ended.cause.localizedDescription)",
            bundle: bundle
        )
    case let refusal as OpenTransactionRefusal:
        return message(for: refusal, bundle: bundle)
    case let lost as OpenTransactionLost:
        return String(
            localized: "The error also ended the transaction that was open, so everything done in it was undone: \(lost.cause.localizedDescription)",
            bundle: bundle
        )
    default:
        return error.localizedDescription
    }
}

private func message(for refusal: OpenTransactionRefusal, bundle: Bundle) -> String {
    switch refusal {
    case .openedElsewhere:
        String(localized: "A transaction opened in the editor is still open. Commit or roll back first.", bundle: bundle)
    case .schemaChange:
        String(
            localized: "A transaction is open, and this database commits it at each schema change. Commit or roll back first.",
            bundle: bundle
        )
    case .schemaChangeWithoutAutocommit:
        String(
            localized: "Autocommit is off, so a transaction is always open, and this database commits it at each schema change. Commit or roll back, then run SET autocommit = 1.",
            bundle: bundle
        )
    case .statementMayCommit:
        String(
            localized: "The statement can commit the transaction that was already open, so it was not run. Commit or roll back first.",
            bundle: bundle
        )
    case .statementMayCommitWithoutAutocommit:
        String(
            localized: "The statement can commit the transaction that is always open while autocommit is off, so it was not run. Commit or roll back, then run SET autocommit = 1.",
            bundle: bundle
        )
    }
}
