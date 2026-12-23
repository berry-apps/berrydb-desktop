import BerryCore
import SwiftUI

/// A query plan in the results pane: what it does in one sentence, where it
/// comes from, then its steps or the server's own rows.
struct PlanResultView: View {
    let plan: PlanResult
    let buffer: ResultBuffer
    /// Shows the rows as the server sent them instead of the steps.
    let showsOriginal: Bool
    var onStop: () -> Void = {}

    var body: some View {
        switch buffer.state {
        case .running: PlanWaitingView(since: plan.requestedAt, onStop: onStop)
        case .cancelled: stopped
        case .failed(let message): QueryErrorView(message: message, title: L("No plan"))
        case .complete:
            switch plan.reading {
            case nil: PlanWaitingView(since: plan.requestedAt, onStop: onStop)
            case .plan(let summary, let outline):
                VStack(alignment: .leading, spacing: 0) {
                    header(PlanSummaryText(summary, engine: plan.engineName))
                    Divider()
                    if showsOriginal { original } else { PlanOutlineView(outline: outline, engineName: plan.engineName) }
                }
            case .stopped: stopped
            case .noSteps: noSteps
            case .unreadable(let isTooLarge):
                VStack(alignment: .leading, spacing: 0) {
                    unreadableNotice(isTooLarge: isTooLarge)
                    Divider()
                    original
                }
            }
        }
    }

    private func header(_ text: PlanSummaryText) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            Text(verbatim: text.headline)
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if !text.notes.isEmpty {
                Text(verbatim: text.notes.joined(separator: " "))
                    .font(.callout)
            }
            if let advice = text.advice {
                Text(verbatim: advice)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            source(mark: .estimated, L("Estimated, not run"))
        }
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .modifier(PlanHeaderPadding())
    }

    private func unreadableNotice(isTooLarge: Bool) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            Text(isTooLarge
                ? L("This plan is too large to show as steps, so it is shown in its original form.")
                : L("BerryDB could not read this plan, so it is shown in its original form."))
                .fixedSize(horizontal: false, vertical: true)
            source(mark: .notChecked, L("Not checked"))
        }
        .modifier(PlanHeaderPadding())
    }

    /// Where the plan comes from. The statement and the time are in the help
    /// text, since they matter only once there is doubt.
    private func source(mark: EvidenceMark, _ kind: String) -> some View {
        HStack(spacing: 0) {
            EvidenceLabel(mark: mark, text: kind)
            Text(verbatim: " · \(plan.engineName) · \(plan.connectionName)").lineLimit(1).truncationMode(.middle)
            // The plan is for every row, and Run asks for fewer.
            if let missingRowLimit = plan.missingRowLimit {
                Text(verbatim: " · " + L("Run adds LIMIT \(String(missingRowLimit))")).lineLimit(1).layoutPriority(1)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .help(plan.help)
    }

    private var stopped: some View {
        ContentUnavailableView(L("Stopped before the plan was ready."), systemImage: "stop.circle")
    }

    private var noSteps: some View {
        ContentUnavailableView(
            L("\(plan.engineName) reports no steps for this statement."), systemImage: "list.bullet.indent",
            // `DELETE FROM t` without a condition gives no step and empties
            // the table.
            description: Text(L("That does not mean the statement does little: it can still write or delete rows."))
        )
    }

    /// The numbers are only there to tell which step belongs to which.
    private static let widths: [String: CGFloat] = ["id": 52, "parent": 60, "notused": 64]

    private var original: some View {
        var grid = DataGridView(
            buffer: buffer, isEditable: false, copyFormats: [.csv, .json, .markdown],
            onCopy: { rows, format in
                GridCopy.copy(format: format, buffer: buffer, rowIndexes: rows, tableRef: nil, dialect: nil)
            }
        )
        grid.columnWidths = Self.widths
        return grid
    }
}

private struct PlanHeaderPadding: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, BerryTheme.Space.md)
            .padding(.vertical, BerryTheme.Space.sm + 2)
    }
}

/// Shown from the second on, so that a plan that comes at once does not
/// flash a message first.
private struct PlanWaitingView: View {
    let since: Date
    let onStop: () -> Void

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { context in
            let seconds = Int(context.date.timeIntervalSince(since))
            if seconds >= 1 {
                VStack(spacing: BerryTheme.Space.md) {
                    ProgressView().controlSize(.small)
                    Text(L("Waiting for the plan… \(Self.text(seconds))"))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Button(L("Stop"), action: onStop)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private static func text(_ seconds: Int) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
    }
}

extension PlanResult {
    /// The statement and when its plan was asked for.
    var help: String {
        let limit = 600
        let shown = statement.count > limit ? statement.prefix(limit) + "…" : statement
        return "\(shown)\n" + L("Requested at \(requestedAt.formatted(date: .omitted, time: .standard))")
    }
}
