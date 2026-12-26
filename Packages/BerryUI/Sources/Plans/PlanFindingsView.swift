import BerryCore
import SwiftUI

/// What can make the statement slow, between the summary of a plan and its
/// steps. The first few are shown, the most costly on top.
struct PlanFindingsView: View {
    let outline: PlanOutline
    let engine: String
    let canBeMeasured: Bool
    /// The steps below need room as well.
    let limit: CGFloat
    /// Called with the step of a finding that was clicked.
    let onSelect: (Int) -> Void
    @State private var showsAll = false

    static let shownAtFirst = 3

    var body: some View {
        // As high as its rows, and scrolls where they take too much.
        ViewThatFits(in: .vertical) {
            rows
            ScrollView { rows }
        }
        .frame(maxHeight: max(limit, 60))
        .fixedSize(horizontal: false, vertical: true)
    }

    private var rows: some View {
        let all = outline.findings.list, shown = showsAll ? all[...] : all.prefix(Self.shownAtFirst)
        return VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            ForEach(Array(shown.enumerated()), id: \.offset) { _, finding in row(finding) }
            HStack(spacing: BerryTheme.Space.md) {
                if let note = Self.note(outline, canBeMeasured: canBeMeasured) {
                    Text(verbatim: note).font(.callout).foregroundStyle(.secondary)
                }
                if all.count > shown.count {
                    Button(L("Show All \(all.count) Findings")) { showsAll = true }.buttonStyle(.link)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, BerryTheme.Space.md)
        .padding(.vertical, BerryTheme.Space.sm)
    }

    @ViewBuilder
    private func row(_ finding: PlanFinding) -> some View {
        let text = PlanFindingText(finding, in: outline, engine: engine)
        if let step = finding.step {
            Button { onSelect(step) } label: { PlanFindingRow(text: text).contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .help(L("Go to this step"))
        } else {
            PlanFindingRow(text: text)
        }
    }

    /// What an empty list means, and what an estimated plan cannot tell.
    static func note(_ outline: PlanOutline, canBeMeasured: Bool) -> String? {
        let nothing = outline.findings.list.isEmpty ? L("No problems found by these checks.") : nil
        let more = canBeMeasured
            ? L("These are estimates. Measuring the statement would show more.") : L("These are estimates.")
        let parts = [nothing, outline.isMeasured ? nil : more].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

private struct PlanFindingRow: View {
    let text: PlanFindingText

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
            Image(systemName: "exclamationmark.triangle").imageScale(.small).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                (subject + Text(verbatim: text.observation)).font(.callout)
                Text(verbatim: text.direction).font(.caption).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.leading)
        }
        .accessibilityElement(children: .combine)
    }

    private var subject: Text { text.subject.map { Text(verbatim: $0 + "  ").fontWeight(.semibold) } ?? Text(verbatim: "") }
}
