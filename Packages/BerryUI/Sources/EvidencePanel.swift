import BerryDriverKit
import BerryGraph
import SwiftUI

/// A mark that opens a panel about what it stands beside.
struct MarkButton<Panel: View>: View {
    let mark: EvidenceMark
    /// Nil for the mark alone, which then needs `spoken`.
    let text: String?
    /// What the panel answers.
    let question: String
    /// The words for VoiceOver, where nothing else on the page says them.
    var spoken: String?
    @ViewBuilder let panel: Panel
    @State private var isOpen = false

    var body: some View {
        Button { isOpen = true } label: {
            Group {
                if let text {
                    // The dots say without colour that there is more to read.
                    EvidenceLabel(mark: mark, text: text, alignment: .firstTextBaseline).underline(pattern: .dot)
                } else {
                    Image(systemName: mark.symbolName).imageScale(.small)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(question)
        .accessibilityLabel([spoken, question].compactMap(\.self).joined(separator: ". "))
        .popover(isPresented: $isOpen, arrowEdge: .bottom) { panel }
    }
}

/// The mark of a number.
struct EvidenceButton: View {
    let evidence: Evidence
    let text: String
    /// See `MarkButton.spoken`.
    var spoken: String?

    var body: some View {
        MarkButton(mark: evidence.mark, text: text, question: EvidenceText.question(about: evidence), spoken: spoken) { EvidencePanel(evidence: evidence) }
    }
}

/// Where a number or a finding comes from and how old it is. It has only what
/// was read with it and asks for nothing itself.
struct EvidencePanel: View {
    let evidence: Evidence
    var now = Date()

    var body: some View {
        MarkPanel(
            question: EvidenceText.question(about: evidence), answer: EvidenceText.summary(of: evidence),
            lines: EvidenceText.lines(of: evidence, now: now), note: EvidenceText.note(on: evidence)
        )
    }
}

/// What a mark opens: a question, its answer, and what else to know.
struct MarkPanel: View {
    let question: String
    let answer: String
    var lines: [EvidenceText.Line] = []
    var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            Text(verbatim: question)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(databaseText: answer)
            if !lines.isEmpty {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: BerryTheme.Space.md, verticalSpacing: BerryTheme.Space.xs) {
                    ForEach(lines) { line in
                        GridRow {
                            Text(verbatim: line.label)
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            Text(databaseText: line.value)
                                .accessibilityLabel(line.label + ": " + line.value)
                        }
                    }
                }
            }
            if let note { Text(databaseText: note) }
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

    /// What the panel answers. Without a number it says why there is none.
    static func question(about evidence: Evidence) -> String {
        evidence.count == .notCounted ? L("Why is this not known?") : L("How is this known?")
    }

    /// What the number is worth, before where it comes from.
    static func summary(of evidence: Evidence) -> String {
        switch (evidence.count, evidence.source) {
        case (.notCounted, _): reason(of: evidence)
        case (.estimate, .catalog?): L("Read from the catalog of the server, which may be behind.")
        case (_, .catalog?): L("Read from the catalog of the server.")
        case (.estimate, .counters(let since?)?): L("An estimate that the server has kept since \(ReadTime.text(since)).")
        case (.estimate, .counters(nil)?): L("An estimate from the counters of the server, which does not say for certain since when it counts.")
        case (_, .counters(let since?)?): L("Counted by the server since \(ReadTime.text(since)).")
        case (_, .counters(nil)?): L("Counted by the server, which does not say for certain since when.")
        case (_, .names?): L("Concluded from names and types. Nothing was compared.")
        case (.exact, .emptyStorage?): L("No data is stored, so there are no rows.")
        case (.exact, .storedSize?): L("This is the space that the table takes, measured and not estimated.")
        case (.estimate, .storedSize?): L("This is an estimate. The real size can be higher or lower.")
        case (.exact, _): L("Every row was counted.")
        case (.estimate, .tableCount?): L("This count was not made just now, so the number can have changed.")
        case (.estimate, _): L("This is an estimate, not a count. The real number can be higher or lower.")
        case (.atLeast, _): L("The count ended early, so there can be more rows.")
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
        case .storedSize(nil): L("What the database measures of the stored data")
        case .storedSize: L("Statistics that the server keeps")
        case .catalog: L("The catalog of the server")
        case .counters: L("Counters of the server")
        case .names: L("Names and types of the columns")
        }
        var lines = [Line(label: L("Source"), value: origin)]
        let age: Evidence.Age? = switch source {
        case .statistics(let age): age
        case .storedSize(let age): age
        default: nil
        }
        if let age, let text = text(for: age, now: now) {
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

    /// What else to know, and what helps.
    static func note(on evidence: Evidence) -> String? {
        var parts: [String] = []
        if evidence.source == .statistics(.approximate) {
            parts.append(L("The server calls this number approximate and gives no time for it."))
        }
        if evidence.isKeptForADay { parts.append(L("The server can keep this number for up to a day.")) }
        if let command = evidence.refreshCommand { parts.append(L("\(command) refreshes this number.")) }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Why there is no number, or no whole one.
    static func reason(of evidence: Evidence) -> String {
        evidence.reason.map { FindingWords.reason($0, isPartial: evidence.count == .atLeast) } ?? L("Not read")
    }
}
