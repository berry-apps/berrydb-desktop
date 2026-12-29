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

/// The mark of a number, which opens how the number is known.
public struct EvidenceButton: View {
    let evidence: Evidence
    let text: String
    let spoken: String?

    /// - Parameter text: what stands beside the mark.
    /// - Parameter spoken: the words for VoiceOver, where nothing else on the
    ///   page says them.
    public init(evidence: Evidence, text: String, spoken: String? = nil) {
        self.evidence = evidence
        self.text = text
        self.spoken = spoken
    }

    public var body: some View {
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
            lines: EvidenceText.lines(of: evidence, now: now), note: EvidenceText.note(on: evidence, now: now)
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
        switch (count, source) {
        case (.notCounted, _): .notChecked
        // Only what the server answers counts as measured.
        case (_, .definitionText?): .estimated
        case (.exact, _), (.atLeast, _): .measured
        case (.estimate, _), (.sample, _): .estimated
        }
    }
}

/// The words about where a number comes from and how old it is.
public enum EvidenceText {
    struct Line: Identifiable, Equatable {
        let label: String
        let value: String

        var id: String { label }
    }

    /// Whether the panel says more than the words beside the mark, or holds
    /// words that somebody may want to copy.
    static func hasPanel(_ evidence: Evidence) -> Bool {
        if case .failed? = evidence.reason { return true }
        return evidence.source != nil
    }

    /// What the panel answers. Without a number it says why there is none.
    static func question(about evidence: Evidence) -> String {
        evidence.count == .notCounted ? L("Why is this not known?") : L("How is this known?")
    }

    /// What the number is worth, before where it comes from.
    public static func summary(of evidence: Evidence) -> String {
        switch (evidence.count, evidence.source) {
        case (.notCounted, _): reason(of: evidence)
        case (.sample, _):
            evidence.rowsRead.map { L("Taken from a sample of \($0.formatted()) rows. The rest of the table was not read.") }
                ?? L("Taken from a sample. The rest of the table was not read.")
        case (.atLeast, _): L("The count ended early, so there can be more rows.")
        case (_, .unknown?): L("This version of BerryDB does not know how this was read.")
        case (_, .definitionText?): L("BerryDB found this in the text of the definition. The server did not confirm it.")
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
        case (.exact, _): evidence.readFrom == nil ? L("Every row was counted.") : L("The table was read to its end.")
        case (.estimate, .tableCount?): L("This count was not made just now, so the number can have changed.")
        case (.estimate, _): L("This is an estimate, not a count. The real number can be higher or lower.")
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
        case .query where evidence.count == .sample: L("A query that reads some of the rows")
        case .query: L("A query that counts the rows")
        case .storedSize(nil): L("What the database measures of the stored data")
        case .storedSize: L("Statistics that the server keeps")
        case .catalog: L("The catalog of the server")
        case .counters: L("Counters of the server")
        case .names: L("Names and types of the columns")
        case .definitionText: L("The text of the definition")
        case .unknown: L("Not known to this version of BerryDB")
        }
        var lines = [Line(label: L("Source"), value: origin)]
        let age: Evidence.Age? = switch source {
        case .statistics(let age): age
        case .storedSize(let age): age
        case .tableCount, .emptyStorage, .query, .catalog, .counters, .names, .definitionText, .unknown: nil
        }
        if let age, let text = text(for: age, now: now) {
            lines.append(Line(label: L("Statistics from"), value: text))
        }
        if let rows = evidence.rowsRead { lines.append(Line(label: L("Rows read"), value: rows.formatted())) }
        // The note has both times of a reading in parts.
        if let readAt = evidence.readAt, evidence.readFrom == nil { lines.append(Line(label: L("Read at"), value: ReadTime.text(readAt, now: now))) }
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
    static func note(on evidence: Evidence, now: Date = Date()) -> String? {
        var parts: [String] = []
        // One that ended early need not have come to all its places.
        let early = evidence.count == .sample ? evidence.reason.map(whyItEndedEarly) : nil
        if let early { parts.append(early) }
        if let kind = evidence.sampleKind { parts.append(text(for: kind, isWhole: early == nil)) }
        if let times = Self.times(of: evidence, now: now) { parts.append(times) }
        if evidence.source == .statistics(.approximate) {
            parts.append(L("The server calls this number approximate and gives no time for it."))
        }
        if evidence.isKeptForADay { parts.append(L("The server can keep this number for up to a day.")) }
        if let command = evidence.refreshCommand { parts.append(L("\(command) refreshes this number.")) }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Of a reading in parts, what can have changed between them.
    static func times(of evidence: Evidence, now: Date = Date()) -> String? {
        guard let start = evidence.readFrom, let end = evidence.readAt else { return nil }
        let (from, to) = (ReadTime.text(start, now: now), ReadTime.text(end, now: now))
        return L("Read in parts from \(from) to \(to). Rows that changed meanwhile can be counted twice or not at all.")
    }

    /// The words about a reason speak of a count, which a sample is not.
    private static func whyItEndedEarly(_ reason: Evidence.Reason) -> String {
        switch reason {
        case .stopped: return L("The sample was stopped before its end.")
        case .tookTooLong: return L("The sample ended early, because it took too long.")
        case .stoppedByServer, .connectionLost, .serverError, .cannotCompare, .onlyWhenAsked, .readsWholeTable, .runsView, .viewHoldsNoRows,
             .noStatistics, .notGiven, .failed, .missingRight, .serverDoesNotCount, .engineHasNone, .overLimit, .rowsNotChecked,
             .rowsCheckedInPart, .tableChanged, .unknown:
            let words = FindingWords.reason(reason)
            return L("The sample ended early.") + " " + words + (words.hasSuffix(".") ? "" : ".")
        }
    }

    /// What the sample can miss.
    private static func text(for kind: Evidence.SampleKind, isWhole: Bool) -> String {
        let pages = L("The sample is made of whole pages of storage. Rows in one page were often written at about the same time, so they can be more alike than the rest.")
        return switch kind {
        case .pages: pages
        case .pagesUncommitted: pages + " " + L("It can hold rows that were not committed yet.")
        case .spreadByKey:
            isWhole
                ? L("The sample was read at evenly spaced places between the smallest and the largest key. Where the keys have large gaps, it can show the table less well.")
                : L("It was to be read at evenly spaced places between the smallest and the largest key, and some of them are missing.")
        case .firstAndLast:
            isWhole
                ? L("The sample is the first and the last rows in the order of the key. It has nothing from between them.")
                : L("It was to have the first and the last rows in the order of the key, and some of them are missing.")
        case .first: L("The sample is the rows that came first, which can be mostly old ones.")
        case .unknown: L("This version of BerryDB does not know how the rows were chosen.")
        }
    }

    /// Why there is no number, or no whole one.
    static func reason(of evidence: Evidence) -> String {
        evidence.reason.map { FindingWords.reason($0, isPartial: evidence.count == .atLeast) } ?? L("Not read")
    }
}
