import AppKit
import BerryCore
import BerryDriverKit
import SwiftUI

/// What can be done with the plan in the results pane: shown as steps or as
/// the server sent it, copied and saved.
struct PlanActions: View {
    let plan: PlanResult
    let buffer: ResultBuffer
    @Binding var showsOriginal: Bool
    /// Where the plan can be saved and compared; nil for one that was saved.
    var library: PlanLibrary?
    var resultID: EditorResult.ID?
    /// Whether the plan has a `?` for each value in its conditions.
    var leavesOutValues = false

    var body: some View {
        if case .plan(let summary, let outline) = plan.reading {
            if let library, let kept = plan.kept {
                PlanCompareMenu(shown: ComparedPlan(plan: kept, place: .shown), library: library, shownID: resultID)
                ReplaySaveButton(help: L("Save this plan for later comparison")) { note in
                    library.save(
                        kept, isMeasured: outline.isMeasured, milliseconds: outline.executionTime, note: note,
                        holdsParameterValues: plan.holdsParameterValues
                    )
                }
                .id(resultID)
            }
            Picker(L("Show the plan as"), selection: $showsOriginal) {
                Text(L("Steps")).tag(false)
                Text(L("Original")).tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            action(L("Copy as Markdown"), systemImage: "doc.on.doc") {
                GridCopy.write(plan.markdown(summary, outline), formulaProtected: false)
            }
        }
        // Also for a plan that could not be read, which is the one to send
        // to somebody else.
        if plan.reading != nil, buffer.rowCount > 0 {
            action(
                L("Save Original…"), systemImage: "square.and.arrow.down", help: saveHelp
            ) { save() }
            Divider().frame(height: 14)
        }
    }

    private var saveHelp: String {
        let content = leavesOutValues
            ? L("Save the plan of the server with “?” in place of values.")
            : L("Save the plan as the server sent it. It contains the values from the statement's conditions.")
        guard buffer.planDocument == nil else { return content }
        return content + " " + L("In the CSV file, text starting with =, +, - or @ gets a leading apostrophe, so that a spreadsheet does not run it as a formula.")
    }

    private func action(_ title: String, systemImage: String, help: String? = nil, _ perform: @escaping () -> Void) -> some View {
        Button(action: perform) { Image(systemName: systemImage) }
            .buttonStyle(.iconAction)
            .help(help ?? title)
            .accessibilityLabel(title)
    }

    private func save() {
        let original = buffer.originalPlan
        guard let url = ExportPanel.chooseFile(named: "plan", fileExtension: original.fileExtension) else { return }
        do {
            try Data(original.text.utf8).write(to: url, options: .atomic)
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

extension ResultBuffer {
    /// The plan when the server sent it as one document.
    var planDocument: String? {
        guard columns.count == 1 else { return nil }
        switch rows.first?.first {
        case .json(let text): return text
        // MySQL and MariaDB send it as text, SQL Server as XML, and a saved
        // plan of PostgreSQL is text as well.
        case .text(let text) where ["{", "["].contains(text.first) || text.hasPrefix("<ShowPlanXML"): return text
        default: return nil
        }
    }

    /// The plan as the server sent it: its document, or its rows on an engine
    /// that has no file format for a plan.
    var originalPlan: (text: String, fileExtension: String) {
        // SQL Server's own tools open the file by this name.
        if let planDocument { return (planDocument, planDocument.first == "<" ? "sqlplan" : "json") }
        return (ClipboardFormatter.csv(columns: columns, rows: rows), "csv")
    }
}

extension PlanOutline {
    var kind: String { isMeasured ? L("Measured") : L("Estimated, not run") }

    var costText: String? {
        isMeasured ? nil : totalCost.map { L("cost \(PlanNumberText.cost($0))") }
    }
}

extension PlanResult {
    /// What Run does in another way: the plan is for every row, can be for any
    /// value of the parameters, and can leave out what the statement writes.
    var differencesFromRun: [String] {
        var differences: [String] = []
        if let missingRowLimit { differences.append(L("Run returns at most \(missingRowLimit) rows")) }
        if standsForWrite { differences.append(L("Plan of the SELECT only")) }
        if isForAnyValue { differences.append(L("Estimated without the parameter values")) }
        return differences
    }

    /// Why the plan is not the one for the values, and what shows that one.
    /// Only SQL Server leaves them out.
    var valuesNote: String? {
        guard isForAnyValue else { return nil }
        let reason = L("SQL Server estimated this for any parameter values, because it gave no plan for yours. That usually needs the permission VIEW SERVER STATE, on Azure SQL Database VIEW DATABASE STATE. There is none for EXEC or a very long text in the statement.")
        return canBeMeasured ? reason + " " + L("Run and Measure uses your values.") : reason
    }

    /// What the tab says about the plan and all of its steps, to paste where
    /// others read it. So the connection is not named.
    func markdown(_ summary: PlanSummary, _ outline: PlanOutline) -> String {
        let words = PlanSummaryText(summary, engine: engineName)
        let origin = [kind ?? outline.kind, outline.costText, engineName].compactMap(\.self)
        let facts = (origin + differencesFromRun).joined(separator: " · ")
        let source = [facts, substituteNotice?.detail].compactMap(\.self).joined(separator: "\n\n")
        let columns = PlanOutlineView.Column.shown(for: outline)
        let table = ClipboardFormatter.markdown(
            columns: columns.map { ColumnMeta(name: $0.title(in: outline, engineName: engineName), declaredType: "") },
            rows: outline.items.map { item in columns.map { .text(Self.cell($0, item)) } }
        )
        let paragraphs = [words.headline, words.notes.joined(separator: " "), words.advice ?? "", valuesNote ?? "", source, Self.findings(outline, engine: engineName), table]
        return paragraphs.filter { !$0.isEmpty }.joined(separator: "\n\n") + "\n"
    }

    private static func findings(_ outline: PlanOutline, engine: String) -> String {
        outline.findings.list.map { finding in
            let text = PlanFindingText(finding, in: outline, engine: engine)
            return "- " + [text.subject.map { "\($0):" }, text.observation, text.direction].compactMap(\.self).joined(separator: " ")
        }.joined(separator: "\n")
    }

    private static func cell(_ column: PlanOutlineView.Column, _ item: PlanOutline.Item) -> String {
        let text = column.text(of: item)
        switch column {
        // Markdown drops ordinary spaces at the start of a cell.
        case .action where item.step.depth > 0:
            return String(repeating: "\u{2003}", count: item.step.depth) + "└ " + text
        default: return text
        }
    }
}
