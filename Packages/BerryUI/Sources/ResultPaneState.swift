import BerryCore
import BerryDriverKit
import Foundation

/// What is open in the results pane of an editor. It belongs to the document,
/// not to the view: the tabs of a pane share one view, and a run from the menu
/// bar has to open a failure as well.
struct ResultPaneState {
    /// What was chosen, by the user or by a failure. Nil, or a tab that is
    /// gone, stands for the first result.
    var selected: ResultTabKey?
    /// Data vs Info sub-tab inside a result.
    var subTab = ResultSubTab.data
    /// Whether only the tab bar is visible.
    var isCollapsed = false
    /// Whether a plan is shown as the rows it came in.
    var showsPlanGrid = false
    /// The step of each plan that is selected, by its place in the plan.
    var selectedSteps: [EditorResult.ID: Int] = [:]

    /// Brings `tab` in sight, whatever was open before.
    mutating func open(_ tab: ResultTabKey?) {
        selected = tab
        isCollapsed = false
    }
}

/// Result tab navigation keys.
enum ResultTabKey: Hashable {
    case message
    case summary
    case error(EditorResult.ID)
    case result(EditorResult.ID)
}

enum ResultSubTab: Hashable {
    case data
    case info
}

extension EditorResult {
    /// Why the statement failed; nil when it did not.
    var failure: QueryFailure? { buffer.failure }

    /// A SELECT that returned 0 rows still counts — network drivers ship no
    /// columns for an empty table, so it keeps its tab, with columns seeded
    /// from the catalog. A failed statement has the error tab, and this one
    /// only for rows that came before the failure.
    var isResultSet: Bool {
        if failure != nil { return buffer.rowCount > 0 }
        if followsResultSet, buffer.state == .running { return true }
        // A plan that has no steps is still the answer to Explain.
        if !buffer.columns.isEmpty || plan != nil { return true }
        guard buffer.state == .complete else { return false }
        let head = sql.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return head.hasPrefix("select") || head.hasPrefix("with") || head.hasPrefix("table")
    }
}

extension EditorDocument {
    /// Result sets (statements with columns), numbered sequentially. Plans
    /// that are shown as plans are numbered on their own.
    var resultSets: [(number: Int, result: EditorResult)] {
        var output: [(Int, EditorResult)] = []
        var number = 0, planNumber = 0
        for result in results where result.isResultSet {
            if result.plan == nil { number += 1 } else { planNumber += 1 }
            output.append((result.plan == nil ? number : planNumber, result))
        }
        return output
    }

    /// At most one, since a run stops at its first failure.
    var failedResult: EditorResult? { results.first { $0.failure != nil } }

    /// The tab that is shown, by default the first result set.
    var shownTab: ResultTabKey {
        switch pane.selected {
        case .message?, .summary?:
            if !hasOnlyPlans, let selected = pane.selected { return selected }
        case .error(let id)?:
            if failedResult?.id == id { return .error(id) }
        case .result(let id)?:
            if resultSets.contains(where: { $0.result.id == id }) { return .result(id) }
        case nil:
            break
        }
        return resultSets.first.map { .result($0.result.id) } ?? .message
    }

    /// The statements of the last run, those it did not come to included.
    var statementCount: Int { max(startedCount, results.count) + notRunCount }

    func count(of state: ResultBuffer.State) -> Int { results.count(where: { $0.buffer.state == state }) }

    /// That the text was edited since, then which statement of a script
    /// failed, by its words where its line is not shown, and how many were
    /// left out after it.
    func failureNotes(driver: DriverID?) -> [String] {
        var notes = failurePlace != nil && failedText != text ? [L("The line is counted in the text as it was run.")] : []
        let total = statementCount
        guard total > 1, let index = results.firstIndex(where: { $0.failure != nil }) else { return notes }
        let hasLine = failurePlace?.hasLine == true
        // The run stopped at it, so it is the last one that started.
        let number = total - notRunCount
        notes.append(L("Statement \(number) of \(total)") + (hasLine ? "" : ": " + results[index].label(driver: driver)))
        switch number {
        case 1: break
        case 2: notes.append(L("The statement before it ran."))
        default: notes.append(L("The \(number - 1) statements before it ran."))
        }
        switch notRunCount {
        case 0: break
        case 1: notes.append(L("1 statement was not run."))
        default: notes.append(L("\(notRunCount) statements were not run."))
        }
        return notes
    }
}
