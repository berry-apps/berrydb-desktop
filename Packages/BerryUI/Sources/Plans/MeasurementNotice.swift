import BerryCore
import Foundation
import SwiftUI

/// Why there is no plan of a statement that was to be measured, when it was
/// not the statement that failed.
struct MeasurementNotice: Equatable, Sendable {
    var title: String
    var detail: String?
    /// Whether something is left that the user has to look after.
    var isWarning = false
    var isAtLimit = false

    /// `measurement` is nil when it did not come to a run. Nil for an error of
    /// another kind.
    init?(_ error: any Error, of measurement: StatementMeasurement?, engine: String, bundle: Bundle = berryModuleBundle) {
        func text(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: bundle) }
        let isWrite = measurement?.isWrite == true
        switch error {
        case let refusal as MeasurementRefused:
            title = text("This statement cannot be measured.")
            detail = Self.reason(refusal, engine: engine, text)
        case MeasurementEnded.stopped:
            title = isWrite ? text("Stopped. The changes were rolled back.") : text("Stopped before the statement was measured.")
        case MeasurementEnded.neverSent:
            title = text("Stopped before the statement was measured.")
            detail = text("The statement did not run.")
        case MeasurementEnded.timeLimit(let limit):
            let limit = limit.formatted(.units(allowed: [.minutes, .seconds], width: .wide))
            title = text("Stopped at the time limit of \(limit).")
            detail = isWrite ? text("The changes were rolled back.") : nil
            isAtLimit = true
        case MeasurementEnded.noConnection:
            title = text("No connection could be opened for the measurement.")
            detail = text("The statement did not run.")
        case MeasurementEnded.lost:
            title = text("The connection was lost, so the result is unknown.")
            detail = isWrite
                ? text("The server rolls back when a connection ends, but it did not confirm that. Check the data before you try again.")
                : text("The statement was not tried again.")
            isWarning = isWrite
        case MeasurementEnded.notUndone(let unconfirmed, let cause):
            let notice = MeasurementNotice(unconfirmed, cause: cause, bundle: bundle)
            (title, detail, isWarning) = (notice.title, notice.detail, notice.isWarning)
        default: return nil
        }
    }

    /// Says that a plan is of the query of a write and not of the write.
    init(plannedByQuery engine: String, bundle: Bundle = berryModuleBundle) {
        title = String(localized: "This is the plan of the SELECT that finds the rows.", bundle: bundle)
        detail = String(
            localized: "On a read-only connection, \(engine) makes plans only for queries. What it costs to write or lock the rows is missing, and the server can choose another plan for the statement itself.",
            bundle: bundle
        )
    }

    /// `cause` is the error of a statement that failed.
    init(_ unconfirmed: Unconfirmed, cause: String? = nil, bundle: Bundle = berryModuleBundle) {
        func text(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: bundle) }
        let more: [String]
        switch unconfirmed {
        case .refused(let message):
            title = text("The server did not confirm that the changes were rolled back.")
            more = [message, text("The connection was closed. That rolls back a transaction that is still open. Check the data to be sure.")]
        case .connectionLost:
            title = text("The connection was lost while the changes were being undone.")
            more = [text("The server finishes that by itself. Until then the rows stay locked. Whether a trigger kept something is not known. Check the data to be sure.")]
        case .committed:
            title = text("A trigger committed the changes, so they were not rolled back.")
            more = [text("Check the data, and undo the changes yourself if you do not want them.")]
        case .endedEarly:
            title = text("The transaction ended before BerryDB rolled it back.")
            more = [text("The changes of the statement are undone. If a trigger changed something after that, it stays. Check the data to be sure.")]
        case .partly(let message):
            title = text("Not all changes could be rolled back.")
            more = [message, text("A table without transactions keeps its changes, also those a trigger made. Check the data.")]
        case .notWaitedFor:
            title = text("The server had not finished undoing the changes.")
            more = [text("The server finishes that by itself. Until then the rows stay locked. Whether a trigger kept something is not known. Check the data to be sure.")]
        }
        let failure = cause.map { text("The statement failed: \($0)") }
        detail = ([failure ?? ""] + more).filter { !$0.isEmpty }.joined(separator: "\n")
        isWarning = true
    }

    private static func reason(_ refusal: MeasurementRefused, engine: String, _ text: PlanSummaryText.Lookup) -> String {
        switch refusal {
        case .onlyEstimates: text("\(engine) only estimates. It cannot measure a statement.")
        case .notOneStatement: text("Only one statement at a time can be measured.")
        case .otherStatement: text("Only SELECT, INSERT, UPDATE, DELETE and MERGE can be measured.")
        case .asksForPlan: text("It already asks for a plan. Take that part out to measure the statement.")
        case .unclear: text("BerryDB cannot tell for certain what this statement does, so it does not run it to measure it.")
        case .actsOutside: text("It calls a function whose effect a rollback does not undo.")
        case .runsProcedure: text("It runs a procedure or a text with EXEC, which can do more than a rollback undoes.")
        case .otherServer: text("It names a table of another server, where a rollback may not reach.")
        case .insertOnMySQL: text("MySQL does not measure an INSERT. Explain shows its estimated plan.")
        case .parametersOnMariaDB:
            text("BerryDB does not measure a statement with parameters on MariaDB. Write the values into the statement.")
        case .oneTableOnMySQL:
            text("MySQL measures an UPDATE or DELETE only when it names more than one table. Explain shows its estimated plan.")
        case .needsNewerServer(let version): text("This needs MySQL 8.3 or later. The server is version \(version).")
        case .tableWithoutTransactions(let table):
            text("The table \(table) has no transactions, so a change to it could not be rolled back.")
        case .foreignTable(let table):
            text("The table \(table) is kept outside this database, where a rollback may not reach.")
        case .view(let view): text("It names the view \(view). Whether all tables behind a view have transactions is not known.")
        }
    }
}

struct MeasurementNoticeView: View {
    let notice: MeasurementNotice
    let onChangeLimit: (() -> Void)?

    var body: some View {
        ContentUnavailableView {
            Label(notice.title, systemImage: notice.isWarning ? "exclamationmark.triangle" : "stopwatch")
        } description: {
            if let detail = notice.detail { Text(verbatim: detail).textSelection(.enabled) }
        } actions: {
            if notice.isAtLimit, let onChangeLimit { Button(L("Change the Limit…"), action: onChangeLimit) }
        }
    }
}

/// Above a plan whose changes may still be there.
struct MeasurementWarning: View {
    let notice: MeasurementNotice
    var symbol = "exclamationmark.triangle.fill"
    var color = Color.orange

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: notice.title).font(.callout.weight(.semibold))
                if let detail = notice.detail { Text(verbatim: detail).font(.callout).textSelection(.enabled) }
            }
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, BerryTheme.Space.md)
        .padding(.vertical, BerryTheme.Space.sm)
        .accessibilityElement(children: .combine)
    }
}
