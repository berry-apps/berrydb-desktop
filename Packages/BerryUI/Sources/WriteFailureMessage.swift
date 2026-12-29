import BerryCore
import BerryDriverKit
import Foundation

/// Statements shown in each list of a message; a longer list ends in a count.
private let listedStatements = 5
/// Characters of each one shown.
private let listedStatementLength = 160

/// The message for a write that failed: the grid's edits, a designer or an
/// import. BerryCore's errors about the transaction around the statements are
/// written here because its text is not translated; any other error keeps its
/// own description. `namingTheRest` also lists what was not applied, for the
/// grid, which keeps those edits staged, and for the designers. `ownReason`
/// takes the place of what the server says about a statement of a run.
/// `bundle` holds the translations; tests pass a single language's.
func writeFailureMessage(
    _ error: any Error, namingTheRest: Bool = false, ownReason: String? = nil, bundle: Bundle = berryModuleBundle
) -> String {
    switch error {
    case let partial as PartialApplyError:
        let list = statementList(partial.applied, bundle: bundle)
        // On its own that error means that nothing was applied.
        let reason = if let ownReason {
            ownReason
        } else if let changed = partial.failedAt.error as? TableChangedError {
            String(
                localized: "The table “\(changed.table.name)” was changed in the database in the meantime, so this statement was not run.",
                bundle: bundle
            )
        } else {
            writeFailureMessage(partial.failedAt.error, bundle: bundle)
        }
        // The count comes first: the grid's status bar shows one line.
        let message = String(
            localized: "\(partial.applied.count) of \(partial.total) statements were applied and stay in the database. The next one failed: \(reason)\nApplied:\n\(list)",
            bundle: bundle
        )
        let whole = namingTheRest ? message + "\n" + notApplied(partial, bundle: bundle) : message
        if !partial.restoring.isEmpty {
            // First, since the sheet shows the start of a long message.
            let title = restoringTabTitle(for: partial.restoring, bundle: bundle)
            guard restoresForeignKeys(partial.restoring) else {
                let gone = String(
                    localized: "Something that was to be replaced is gone, and the new one was not added. The tab \"\(title)\" holds the statements that bring it back.",
                    bundle: bundle
                )
                return gone + "\n" + whole
            }
            let gone = String(
                localized: "The old foreign key is gone and the new one was not added. The tab \"\(title)\" holds the statement that brings the old one back.",
                bundle: bundle
            )
            return gone + "\n" + whole
        }
        return whole
    case let undone as UndoneApplyError:
        let (number, reason) = (undone.failedAt.index + 1, ownReason ?? writeFailureMessage(undone.failedAt.error, bundle: bundle))
        let failed = String(localized: "Statement \(number) of \(undone.total) failed: \(reason)", bundle: bundle)
        let rest = if undone.failedMayBeApplied {
            String(localized: "It is not known whether this statement was applied after all. The others were not.", bundle: bundle)
        } else if number == 1 {
            String(localized: "Nothing was applied.", bundle: bundle)
        } else {
            String(localized: "The statements before it were rolled back, so nothing was applied.", bundle: bundle)
        }
        return failed + "\n" + undone.failedStatement + "\n" + rest
    case let unconfirmed as UnconfirmedApplyError:
        let reason = writeFailureMessage(unconfirmed.cause, bundle: bundle)
        return String(
            localized: "The server did not confirm that the statements were saved: \(reason)\nIt is not known whether they are applied.",
            bundle: bundle
        )
    case let unfinished as UnfinishedChangeError:
        // First, since the sheet shows the start of a long message.
        let remains: String
        switch unfinished.remains {
        case .possibleIndex(let name):
            remains = String(localized: "The connection was lost, so whether the index \"\(name)\" was left on the table incomplete is not known. If it was, this statement removes it:", bundle: bundle)
        case .invalidIndex(let name):
            remains = String(localized: "The index \"\(name)\" is incomplete and still on the table. No query uses it, but every write has to update it. This statement removes it:", bundle: bundle)
        case .possibleConstraint(let name):
            remains = String(localized: "The connection was lost, so whether the constraint \"\(name)\" was left on the table without a check of all rows is not known. If it was, this statement removes it:", bundle: bundle)
        case .uncheckedConstraint(let name):
            remains = String(localized: "The constraint \"\(name)\" was added but not checked against all rows. It holds for new and changed rows. This statement removes it:", bundle: bundle)
        case .completedStep(let done, let total):
            return String(
                localized: "Stopped. \(done) of \(total) statements were applied and stay in the database. The last of them had ended before the stop.",
                bundle: bundle
            )
        }
        let removal = unfinished.removal.map { $0 + ";" }
        // That the first step failed does not mean that nothing is left.
        let reason = (unfinished.cause as? UndoneApplyError)?.failedAt.error ?? unfinished.cause
        let cause = writeFailureMessage(reason, namingTheRest: namingTheRest, bundle: bundle)
        return [remains, removal, cause].compactMap { $0 }.joined(separator: "\n")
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
    case let conflict as RowConflictError:
        return message(for: conflict, bundle: bundle)
    case let repeated as RepeatedHourError:
        return message(for: repeated, bundle: bundle)
    case let changed as TimeZoneChangedError:
        return message(for: changed, bundle: bundle)
    case let changed as TableChangedError:
        return String(
            localized: "The table \"\(changed.table.name)\" has changed since it was opened here, so nothing was applied. Close this tab and open the table again to edit it.",
            bundle: bundle
        )
    case is DatabaseLockedError:
        return String(
            localized: "The database is in use by another program. Nothing was changed. Try again, or close it there first.",
            bundle: bundle
        )
    case let failure as TableRebuildError:
        return message(for: failure, bundle: bundle)
    case let found as RowsInTheWayError:
        return SchemaReviewText.note(of: found.requirement, result: .found, bundle: bundle).text + " " + String(
            localized: "Nothing was changed. \"Check the Data\" opens a query that lists them.", bundle: bundle
        )
    case let unchecked as UncheckedObjectsError:
        // A database can have hundreds of them.
        let names = unchecked.objects.prefix(10).joined(separator: ", ") + (unchecked.objects.count > 10 ? ", …" : "")
        return String(
            localized: "This server doesn't check whether views and triggers still work after a column is removed or renamed, so nothing was applied. Remove them first and create them again afterwards: \(names)",
            bundle: bundle
        )
    case let refused as BlockedEditsError:
        return refused.edits.map { blockedEditMessage($0, bundle: bundle) }.joined(separator: "\n")
    case let incomplete as CSVImporter.IncompleteBinaryValue:
        return String(
            localized: "Line \(incomplete.line): the value for the binary column “\(incomplete.column)” is not complete hexadecimal text such as 0x48656C6C6F. An export of an earlier version holds only the start of a long binary value; export the table again. Nothing was imported.",
            bundle: bundle
        )
    case let missing as CSVImporter.MissingKeyValue:
        return String(
            localized: "Line \(missing.line): the key column “\(missing.column)” has no value, so the row cannot be compared with those of the table. Nothing was imported.",
            bundle: bundle
        )
    case is CSVImporter.ModeNeedsTransactions:
        return String(
            localized: "The storage engine of the table cannot undo an import, so rows can only be added.", bundle: bundle
        )
    case is CSVImporter.TableChangedDuringImport:
        return String(
            localized: "Another session changed rows of the table during the import. Nothing was imported. Start it again.",
            bundle: bundle
        )
    case is CSVFile.Changed:
        return String(
            localized: "The file has changed since it was chosen. Choose it again to import it. Nothing was imported.",
            bundle: bundle
        )
    case let broken as DriverError where namesABrokenObject(broken):
        let advice = String(
            localized: "This view or trigger was already broken: repair or remove it, then try again.", bundle: bundle
        )
        return broken.localizedDescription + "\n" + advice
    case is CancellationError:
        return DriverError.cancelled.localizedDescription
    default:
        return error.localizedDescription
    }
}

private func message(for failure: TableRebuildError, bundle: Bundle) -> String {
    switch failure {
    case .transactionOpen:
        String(
            localized: "A transaction is open, and SQLite can't replace a table inside it. Commit it or roll it back first. Nothing was changed.",
            bundle: bundle
        )
    case .settingIgnored(let name):
        String(
            localized: "SQLite did not take the setting \(name), without which other tables could lose rows. Nothing was changed.",
            bundle: bundle
        )
    case .nullValues(let column, let table):
        String(
            localized: "Column \"\(column)\" of \"\(table)\" is to refuse NULL, and there are rows that hold NULL in it. Give them a value first. Nothing was changed.",
            bundle: bundle
        )
    case .rowsMissing(let table, let before, let after):
        String(
            localized: "The copy of \"\(table)\" has \(after) rows instead of \(before), so it was discarded. Nothing was changed.",
            bundle: bundle
        )
    case .brokenKey(let table, let parent, let rows):
        String(
            localized: "Rows of \"\(table)\" that would refer to a missing row of \"\(parent)\": \(rows). Nothing was changed.",
            bundle: bundle
        )
    case .tableRemoved(let table):
        String(
            localized: "SQLite copies a table for this change and can't check meanwhile whether other rows still need \"\(table)\", which is removed in the same step. Nothing was changed. Remove the table first, on its own.",
            bundle: bundle
        )
    }
}

/// Whether SQLite refused a schema change because of a view or trigger that
/// failed before it. For one that the change itself would break, the message
/// goes on with "after drop column" or "after rename" behind the name
/// (observed with SQLite 3.54.0).
private func namesABrokenObject(_ error: DriverError) -> Bool {
    let message = error.detail
    guard message.contains("error in view ") || message.contains("error in trigger ") else { return false }
    return !message.contains(" after drop column: ") && !message.contains(" after rename: ")
}

/// The editor tab with `PartialApplyError.restoring`.
func restoringTabTitle(for statements: [String], bundle: Bundle = berryModuleBundle) -> String {
    restoresForeignKeys(statements)
        ? String(localized: "Restore foreign key", bundle: bundle) : String(localized: "Restore what was removed", bundle: bundle)
}

private func restoresForeignKeys(_ statements: [String]) -> Bool { statements.allSatisfy { $0.contains(" FOREIGN KEY ") } }

/// For work that wrote nothing because it waits for a lock only so long.
let tableLockedMessage = L("Another session has locked a table, as while it changes it. Nothing was written. Try again when it is done.")

/// The message for grid edits that failed on `session`: what stays saved and
/// what does not, as far as that is known. An edit that failed first is
/// thrown as it came, and without a transaction to undo it, it can be saved
/// all the same; some drivers say so in the error.
func gridWriteFailureMessage(_ error: any Error, on session: Session, bundle: Bundle = berryModuleBundle) -> String {
    let message = writeFailureMessage(error, namingTheRest: true, bundle: bundle)
    guard !(error is PartialApplyError), !session.supportsTransactions, session.mayHaveApplied(error),
          (error as? DriverError)?.isWriteOutcomeUnknown != true
    else { return message }
    return message + "\n" + outcomeUnknownNote(bundle: bundle)
}

private func outcomeUnknownNote(bundle: Bundle) -> String {
    String(
        localized: "The server did not confirm the result, so it may have been applied. Check the row before you apply it again.",
        bundle: bundle
    )
}

/// The message for a run that failed after a review of its statements, which
/// stay on screen. The words of the server are enough where one statement was
/// shown, unless it may be applied after all. `isDesigner` when they are the
/// edits of a table in its own tab: there they are enough for several too, and
/// a table that has changed has to be opened again, not only the review.
/// `ownReason` as in `writeFailureMessage`.
func reviewFailureMessage(
    _ error: any Error, isDesigner: Bool = false, ownReason: String? = nil, bundle: Bundle = berryModuleBundle
) -> String {
    switch error {
    case let changed as TableChangedError where !isDesigner:
        String(
            localized: "The table “\(changed.table.name)” was changed in the database after this review was opened, so nothing was applied. Close the review and open it again to see what is different.",
            bundle: bundle
        )
    case let undone as UndoneApplyError where (isDesigner || undone.total == 1) && !undone.failedMayBeApplied:
        ownReason ?? writeFailureMessage(undone.failedAt.error, namingTheRest: true, bundle: bundle)
    default: writeFailureMessage(error, namingTheRest: true, ownReason: ownReason, bundle: bundle)
    }
}

/// The statement that failed and those after it, which were not sent.
private func notApplied(_ partial: PartialApplyError, bundle: Bundle) -> String {
    var lines = [
        String(localized: "Failed:", bundle: bundle), statementList([partial.failedStatement], bundle: bundle),
    ]
    if partial.failedMayBeApplied, (partial.failedAt.error as? DriverError)?.isWriteOutcomeUnknown != true {
        lines.append(outcomeUnknownNote(bundle: bundle))
    }
    if !partial.notRun.isEmpty {
        lines += [String(localized: "Not run:", bundle: bundle), statementList(partial.notRun, bundle: bundle)]
    }
    return lines.joined(separator: "\n")
}

/// One line per statement, the first few of them, and how many are left out.
private func statementList(_ statements: [String], bundle: Bundle) -> String {
    var lines = statements.prefix(listedStatements).map { statement in
        let line = statement.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > listedStatementLength ? line.prefix(listedStatementLength) + "…" : line
    }
    let omitted = statements.count - lines.count
    if omitted > 0 { lines.append(String(localized: "[\(omitted) more lines not shown]", bundle: bundle)) }
    return lines.joined(separator: "\n")
}

private func message(for repeated: RepeatedHourError, bundle: Bundle) -> String {
    let (value, column) = (repeated.value, repeated.column)
    guard let line = repeated.line else {
        return String(
            localized: "Not saved: “\(value)” in “\(column)” is in an hour that comes twice in the time zone of the connection, when the clocks go back. The server could take one for the other. Take this change back to save the others. To make it, run SET time_zone = '+00:00' and reload the rows, which tells the two apart but drops all changes here.",
            bundle: bundle
        )
    }
    return String(
        localized: "Line \(line): “\(value)” for “\(column)” is in an hour that comes twice in the time zone of the connection, when the clocks go back. The server could store the other one. Run SET time_zone = '+00:00' before the import. Nothing was imported.",
        bundle: bundle
    )
}

private func message(for changed: TimeZoneChangedError, bundle: Bundle) -> String {
    guard let zone = changed.zone else {
        return String(
            localized: "Not saved: the time zone of the connection may not be the one these rows were read in, so a time without a zone could mean another row. Reload the rows, which drops these changes, and make them again. If the rows come from a statement with a comment such as /*! … */ or with SET_VAR, run it without that.",
            bundle: bundle
        )
    }
    return String(
        localized: "Not saved: these rows were read in the time zone “\(zone)”, which the connection no longer has, so a time without a zone could mean another row. Run SET time_zone = '\(zone)' and save again. Reloading the rows would drop these changes.",
        bundle: bundle
    )
}

private func message(for conflict: RowConflictError, bundle: Bundle) -> String {
    let table = conflict.table.name
    let row = conflict.rowName ?? String(localized: "new row", bundle: bundle)
    // What happened comes first: the grid's status bar shows one line.
    let what = switch conflict.reason {
    case .changed(let cells):
        String(
            localized: "Not saved: the row \"\(row)\" in \"\(table)\" was changed since it was read. \(changes(in: cells, bundle: bundle)). It now shows the current values. Review your changes again to save over them.",
            bundle: bundle
        )
    case .indistinguishable(let columns):
        String(
            localized: "Not saved: the row \"\(row)\" in \"\(table)\" could not be compared with what was read (\(columns.joined(separator: ", "))). It now shows the current values. Review your changes again to save them without comparing.",
            bundle: bundle
        )
    case .missing:
        String(
            localized: "Not saved: the row \"\(row)\" in \"\(table)\" was deleted since it was read, or its key was changed. Delete the row here or discard the changes to save the others.",
            bundle: bundle
        )
    case .keyNotUnique(let rows):
        String(
            localized: "Not saved: \(rows) rows in \"\(table)\" match \"\(row)\", so the key is not unique.", bundle: bundle
        )
    case .notUpdated:
        String(
            localized: "Not saved: the server left the row \"\(row)\" in \"\(table)\" as it was. A trigger or rule may prevent the change.",
            bundle: bundle
        )
    case .notDeleted:
        String(
            localized: "Not saved: the server did not delete the row \"\(row)\" in \"\(table)\". A trigger or rule may prevent it.",
            bundle: bundle
        )
    // Only an undo looks for these, with messages of its own.
    case .notRestored(let names), .isReferenced(let names):
        names.joined(separator: ", ")
    case .setupChanged:
        conflict.localizedDescription
    case .notInserted:
        String(
            localized: "Not saved: the server did not add the row \"\(row)\" to \"\(table)\". A trigger or rule may prevent it.",
            bundle: bundle
        )
    }
    return what + " " + String(localized: "Nothing was saved and your changes are kept.", bundle: bundle)
}

private func changes(in cells: [RowConflictError.ChangedCell], bundle: Bundle) -> String {
    cells.map { cell in
        let read = RowConflictError.shown(cell.read), current = RowConflictError.shown(cell.current)
        return String(localized: "\(cell.column): was \"\(read)\", is now \"\(current)\"", bundle: bundle)
    }.joined(separator: "; ")
}

private func message(for refusal: OpenTransactionRefusal, bundle: Bundle) -> String {
    switch refusal {
    case .openedElsewhere:
        String(localized: "A transaction opened in the editor is still open. Commit or roll back first.", bundle: bundle)
    case .standsAlone:
        String(
            localized: "A transaction is open, and these statements can't run inside it. Commit or roll back first.", bundle: bundle
        )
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
    case .accountChange:
        String(
            localized: "A transaction is open. A change to an account made in it would be undone with it. Commit or roll back first.",
            bundle: bundle
        )
    }
}
