import BerryDriverKit
import SwiftUI

/// A mark with its words that opens the panel about a number.
struct EvidenceButton: View {
    let evidence: Evidence
    let text: String
    @State private var isOpen = false

    var body: some View {
        Button { isOpen = true } label: {
            // The dots say without colour that there is more to read.
            EvidenceLabel(mark: evidence.mark, text: text)
                .underline(pattern: .dot)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L("How is this known?"))
        .accessibilityLabel(L("How is this known?"))
        .popover(isPresented: $isOpen, arrowEdge: .bottom) { EvidencePanel(evidence: evidence) }
    }
}

/// Where a number comes from and how old it is. It has only what was read
/// with the number and asks for nothing itself.
struct EvidencePanel: View {
    let evidence: Evidence
    var now = Date()

    var body: some View {
        let lines = EvidenceText.lines(of: evidence, now: now)
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            Text(L("How is this known?"))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: EvidenceText.summary(of: evidence))
            if !lines.isEmpty {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: BerryTheme.Space.md, verticalSpacing: BerryTheme.Space.xs) {
                    ForEach(lines) { line in
                        GridRow {
                            Text(verbatim: line.label)
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            Text(verbatim: line.value)
                                .accessibilityLabel(line.label + ": " + line.value)
                        }
                    }
                }
            }
            if let note = EvidenceText.note(on: evidence, now: now) { Text(verbatim: note) }
        }
        .font(.callout)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 300, alignment: .leading)
        .padding()
    }
}

extension Evidence {
    var mark: EvidenceMark {
        switch count {
        case .exact, .atLeast: .measured
        case .estimate: .estimated
        case .notCounted: .notChecked
        }
    }
}

enum EvidenceText {
    struct Line: Identifiable, Equatable {
        let label: String
        let value: String

        var id: String { label }
    }

    /// Whether the panel says more than the words beside the mark, or holds
    /// words that somebody may want to copy.
    static func hasPanel(_ evidence: Evidence) -> Bool {
        switch evidence.reason {
        case .failed?: true
        default: evidence.source != nil
        }
    }

    /// What the number is worth, before where it comes from.
    static func summary(of evidence: Evidence) -> String {
        switch (evidence.count, evidence.source) {
        case (.exact, .emptyStorage?): L("No data is stored, so there are no rows.")
        case (.exact, _): L("Every row was counted.")
        case (.estimate, .tableCount?): L("This count was not made just now, so the number can have changed.")
        case (.estimate, _): L("This is an estimate, not a count. The real number can be higher or lower.")
        case (.atLeast, _): L("The count ended early, so there can be more rows.")
        case (.notCounted, _): reason(of: evidence)
        }
    }

    /// Where the number comes from and how old it is. What does not apply is
    /// left out, but not a date that the server does not give.
    static func lines(of evidence: Evidence, now: Date = Date()) -> [Line] {
        guard let source = evidence.source else { return [] }
        let origin = switch source {
        case .statistics: L("Statistics that the server keeps")
        case .tableCount: L("A count that the table keeps")
        case .emptyStorage: L("The size of the stored data")
        case .query: L("A query that counts the rows")
        }
        var lines = [Line(label: L("Source"), value: origin)]
        if case .statistics(let age) = source, let text = text(for: age, now: now) {
            lines.append(Line(label: L("Statistics from"), value: text))
        }
        if let rows = evidence.rowsRead { lines.append(Line(label: L("Rows read"), value: rows.formatted())) }
        if let readAt = evidence.readAt { lines.append(Line(label: L("Read at"), value: ReadTime.text(readAt, now: now))) }
        return lines
    }

    private static func text(for age: Evidence.Age, now: Date) -> String? {
        switch age {
        case .refreshed(let date): ReadTime.text(date, now: now)
        case .aboutSixHours: L("About the last six hours")
        case .notGiven: L("The server does not say")
        case .approximate: nil
        }
    }

    /// What else to know, and what helps. Statistics of the last day need no
    /// refresh.
    static func note(on evidence: Evidence, now: Date = Date()) -> String? {
        var parts: [String] = [], isOld = true
        if case .statistics(let age)? = evidence.source {
            if case .refreshed(let date) = age { isOld = now.timeIntervalSince(date) > 86_400 }
            if age == .approximate { parts.append(L("The server calls this number approximate and gives no time for it.")) }
        }
        if evidence.isKeptForADay { parts.append(L("The server can keep this number for up to a day.")) }
        if let command = evidence.refreshCommand, isOld { parts.append(L("\(command) refreshes it.")) }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Why there is no number, or no whole one.
    static func reason(of evidence: Evidence) -> String {
        guard let reason = evidence.reason else { return L("Not read") }
        return switch reason {
        case .onlyWhenAsked: L("Not counted, because your own statements would have to wait")
        case .readsWholeTable: L("Not counted, because the server would read the whole table")
        case .tookTooLong: evidence.count == .atLeast ? L("Stopped after a second") : L("Not counted, because it takes more than a second")
        case .stopped: L("The count was stopped")
        case .runsView: L("Not counted, because that would run the view")
        case .viewHoldsNoRows: L("A view holds no rows of its own")
        case .noStatistics: L("Statistics are missing. ANALYZE collects them.")
        case .notGiven: L("The database gives no number")
        case .failed(let words): L("Not read: \(words)")
        }
    }
}
