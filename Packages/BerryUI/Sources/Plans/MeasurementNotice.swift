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
        case MeasurementEnded.notRolledBack(let message):
            title = text("The server did not confirm that the changes were rolled back.")
            detail = [message, text("The connection was closed, which rolls them back as well. Check the data to be sure.")]
                .filter { !$0.isEmpty }.joined(separator: "\n")
            isWarning = true
        default: return nil
        }
    }

    private static func reason(_ refusal: MeasurementRefused, engine: String, _ text: PlanSummaryText.Lookup) -> String {
        switch refusal {
        case .onlyEstimates: text("\(engine) only estimates. It cannot measure a statement.")
        case .notOneStatement: text("Only one statement at a time can be measured.")
        case .otherStatement: text("Only SELECT, INSERT, UPDATE, DELETE and MERGE can be measured.")
        case .asksForPlan: text("It already asks for a plan. Take that part out to measure the statement.")
        case .actsOutside: text("It calls a function whose effect a rollback does not undo.")
        case .insertOnMySQL: text("MySQL does not measure an INSERT. Explain shows its estimated plan.")
        case .oneTableOnMySQL:
            text("MySQL measures an UPDATE or DELETE only when it names more than one table. Explain shows its estimated plan.")
        case .needsNewerServer(let version): text("This needs MySQL 8.3 or later. The server is version \(version).")
        case .tableWithoutTransactions(let table):
            text("The table \(table) has no transactions, so a change to it could not be rolled back.")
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
