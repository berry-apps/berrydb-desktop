import BerryCore
import BerryDriverKit
import Foundation

/// A finding in words: the step it is about, what was seen there with the
/// numbers it rests on, and a direction to look in.
struct PlanFindingText: Equatable {
    /// Nil for what is about the plan as a whole.
    var subject: String?
    var observation: String
    var direction: String

    init(_ finding: PlanFinding, in outline: PlanOutline, engine: String, bundle: Bundle = berryModuleBundle) {
        func text(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: bundle) }
        let item = finding.step.map { outline.items[$0] }
        subject = item.map { item in
            [item.text.action, item.text.target].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        func count(_ number: Double) -> String { PlanNumberText.count(number) }
        func time(_ number: Double) -> String { PlanNumberText.time(number) }
        switch finding.observation {
        case .misestimate(let expected, let actual, let isRepeated):
            observation = isRepeated
                ? text("Expected \(count(expected)) rows in each run, got \(count(actual)) on average.")
                : text("Expected \(count(expected)) rows, got \(count(actual)).")
            direction = text("The server chose this plan by a wrong count. Updating the statistics of the tables can help.")
        case .fullRead(let read):
            observation = Self.observation(read, text)
            direction = Self.direction(read, text)
        case .spill(let spill):
            observation = Self.observation(spill, text)
            direction = text("More memory for the statement, or fewer rows and columns at this point, can avoid it.")
        case .repeats(let runs, let took, let total, let isLookup):
            observation = text("Ran \(count(runs)) times and took \(time(took)) of \(time(total)).")
            direction = isLookup
                ? text("For so many rows, a join that reads the table once can be faster.")
                : text("An index for its condition, or a join that reads the table once, can be faster.")
        case .slowPlanning(let planning, let running, let isKept):
            observation = text("Planning took \(time(planning)), running \(time(running)).")
            direction = isKept
                ? text("Many joins or partitions make planning slow. A prepared statement can keep its plan.")
                : text("Many joins or partitions make planning slow.")
        case .slowCompiling(let compiling, let total):
            observation = text("Compiling the statement took about \(time(compiling)) of \(time(total)).")
            direction = text("For statements as short as this one, compiling (JIT) can cost more than it saves.")
        case .serverSuggests(let index):
            let columns = index.columns.joined(separator: ", "), impact = PlanNumberText.share(index.impact / 100)
            observation = index.included.isEmpty
                ? text("\(engine) suggests an index on \(index.table) (\(columns)) and expects \(impact) less cost.")
                : text("""
                    \(engine) suggests an index on \(index.table) (\(columns)) that includes \
                    \(index.included.joined(separator: ", ")), and expects \(impact) less cost.
                    """)
            direction = text("Each index makes writing a little slower.")
        }
    }

    private static func observation(_ read: PlanFinding.FullRead, _ text: PlanSummaryText.Lookup) -> String {
        let all = PlanNumberText.count(read.read), kept = PlanNumberText.count(read.kept), runs = PlanNumberText.count(read.runs)
        if read.hasDocuments { return text("Examined \(all) documents to keep \(kept).") }
        switch (read.isMeasured, read.runs > 1) {
        case (true, false): return text("Read \(all) rows to keep \(kept).")
        case (true, true): return text("Read \(all) rows in \(runs) runs to keep \(kept).")
        case (false, _) where read.isAtMost: return text("Expected to read up to \(all) rows to keep about \(kept).")
        case (false, false): return text("Expected to read about \(all) rows to keep about \(kept).")
        case (false, true): return text("Expected to read about \(all) rows in \(runs) runs to keep about \(kept).")
        }
    }

    private static func direction(_ read: PlanFinding.FullRead, _ text: PlanSummaryText.Lookup) -> String {
        let columns = read.columns.joined(separator: ", "), indexes = read.indexes.joined(separator: ", ")
        if columns.isEmpty { return text("Check whether an index can answer the condition of this step.") }
        return read.indexes.isEmpty
            ? text("An index on \(read.table) (\(columns)) can avoid it.")
            : text("Indexes that begin with these columns exist and were not used: \(indexes).")
    }

    private static func observation(_ spill: PlanFinding.Spill, _ text: PlanSummaryText.Lookup) -> String {
        func size(_ kilobytes: Double) -> String {
            ByteCountFormatter.string(fromByteCount: Int64(wholePartOf: kilobytes * 1_024) ?? .max, countStyle: .memory)
        }
        switch spill {
        case .sort(let kilobytes?): return text("Did not fit in memory and sorted \(size(kilobytes)) on disk.")
        case .sort(nil): return text("Did not fit in memory and sorted on disk.")
        case .hash(let parts?): return text("Did not fit in memory and was split into \(PlanNumberText.count(parts)) parts on disk.")
        case .hash(nil): return text("Did not fit in memory and was split into parts on disk.")
        case .grouping(let kilobytes?): return text("Did not fit in memory and wrote \(size(kilobytes)) of groups to disk.")
        case .grouping(nil): return text("Did not fit in memory and wrote groups to disk.")
        }
    }
}
