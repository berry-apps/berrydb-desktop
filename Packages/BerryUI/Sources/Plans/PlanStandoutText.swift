import BerryCore
import Foundation

/// The summary of a plan with numbers in words.
///
/// What the step does is always the subject of its sentence, so it is one
/// phrase that fits every sentence. The sentences themselves are whole.
struct PlanStandoutText: Equatable {
    var headline: String
    var notes: [String] = []

    init(_ standout: PlanStandout, _ text: PlanSummaryText.Lookup) {
        let isMeasured = standout.basis == .time
        let took = Self.took(standout, text)
        func amount(_ share: Double, _ isApproximate: Bool) -> String {
            PlanNumberText.share(share, isApproximate: isApproximate, text)
        }
        switch standout.finding {
        case .onlyStep(let work, let rows):
            let sentence = Self.onlyStep(work, rows: isMeasured ? nil : rows, text)
            headline = isMeasured ? "\(took) \(sentence)" : sentence
        case .small:
            headline = isMeasured
                ? took : text("The server expects this to be cheap (cost \(PlanNumberText.cost(standout.total))).")
        case .heaviest(let work, let share, let isApproximate):
            let step = Self.subject(work, isMeasured: isMeasured, text), amount = amount(share, isApproximate)
            headline = isMeasured
                ? "\(took) " + (standout.outside == nil
                    ? text("\(step) took \(amount) of it.") : text("\(step) took \(amount) of the time of the steps."))
                : text("\(step) takes \(amount) of the estimated cost.")
        case .spread(let work, let share, let isApproximate):
            let sentence = text("No single step dominates.")
            headline = isMeasured ? "\(took) \(sentence)" : sentence
            let step = Self.subject(work, isMeasured: isMeasured, text)
            notes = [text("\(step) has the largest part, \(amount(share, isApproximate)).")]
        case .compiling(let time):
            let whole = PlanNumberText.time(standout.total), part = PlanNumberText.time(time)
            headline = text("Took \(whole), about \(part) of it to compile the statement (JIT).")
        case .stepTurnedOff:
            headline = text("The costs of this plan cannot be compared.")
            notes = [text("The plan uses a kind of step that is turned off in the settings of the server.")]
        case .severalStatements:
            headline = text("This statement runs others. The plan does not tell which of them run, or how often.")
        case .noNumbers:
            headline = isMeasured ? took : text("The server gave no cost for this plan.")
            if isMeasured { notes = [text("How much of it each step took by itself is not known.")] }
        }
        if standout.usesStepTurnedOff {
            notes.append(text("The plan uses a kind of step that is turned off in the settings of the server."))
        }
    }

    private static func took(_ standout: PlanStandout, _ text: PlanSummaryText.Lookup) -> String {
        let total = PlanNumberText.time(standout.total)
        // Going from row to row and measuring take a part of every statement,
        // which is nothing to look into.
        guard let outside = standout.outside, outside.isTriggers || outside.time >= standout.total / 2 else {
            return text("Took \(total).")
        }
        let part = PlanNumberText.time(outside.time)
        return outside.isTriggers
            ? text("Took \(total), \(part) of it in triggers.") : text("Took \(total), \(part) of it outside the steps.")
    }

    private static func onlyStep(_ work: PlanWork, rows: Double?, _ text: PlanSummaryText.Lookup) -> String {
        let count = rows.map { $0.rounded() == 1 ? text("one row") : text("\(PlanNumberText.count($0)) rows") }
        switch (work, count) {
        case (.readingAll(let table, _), let count?): return text("Reads every row of \(table) to return about \(count).")
        case (.readingAll(let table, _), nil): return text("Reads every row of \(table).")
        case (.searching(let table, let index), let count?):
            return text("Looks up \(table) by index \(index) to return about \(count).")
        case (.searching(let table, let index), nil): return text("Looks up \(table) by index \(index).")
        case (.readingIndex(let index, _), let count?):
            return text("Reads every entry of index \(index) to return about \(count).")
        case (.readingIndex(let index, let table), nil): return text("Reads every entry of index \(index) on \(table).")
        case (.reading(let table), _): return text("Reads rows of \(table).")
        case (.other(let step), _): return text("This plan has one step: \(step).")
        default: return subject(work, isMeasured: count == nil, text) + "."
        }
    }

    private static func subject(_ work: PlanWork, isMeasured: Bool, _ text: PlanSummaryText.Lookup) -> String {
        func amount(_ number: Double) -> String {
            isMeasured ? PlanNumberText.count(number) : text("about \(PlanNumberText.count(number))")
        }
        func times(_ repeats: PlanRepeats) -> String {
            repeats.isAtMost ? text("up to \(PlanNumberText.count(repeats.times))") : amount(repeats.times)
        }
        switch work {
        case .readingAll(let table, let rows?):
            return rows.rounded() == 1
                ? text("Reading all of \(table) to find one row")
                : text("Reading all of \(table) to find \(amount(rows)) rows")
        case .readingAll(let table, nil): return text("Reading all of \(table)")
        case .reading(let table): return text("Reading \(table)")
        case .readingIndex(let index, _): return text("Reading all of index \(index)")
        case .readingThrough(let table, let index): return text("Reading \(table) through index \(index)")
        case .searching(let table, let index): return text("Looking up \(table) by index \(index)")
        case .searchingAgain(let table, let index, let repeats):
            return text("Looking up \(table) by index \(index) \(times(repeats)) times")
        case .readingAgain(let table, let repeats): return text("Reading \(table) \(times(repeats)) times")
        case .readingManyTimes(let table): return text("Reading \(table) again and again")
        case .searchingManyTimes(let table, let index):
            return text("Looking up \(table) by index \(index) again and again")
        case .fetchingManyTimes(let table): return text("Fetching rows of \(table) again and again")
        case .fetching(let table): return text("Fetching rows of \(table)")
        case .fetchingAgain(let table, let repeats): return text("Fetching rows of \(table) \(times(repeats)) times")
        case .joining(let first, let second): return text("Joining \(first) and \(second)")
        case .joiningMany(let count): return text("Joining the results of \(count) tables")
        case .sorting(let rows): return text("Sorting \(amount(rows)) rows")
        case .grouping(let rows): return text("Grouping \(amount(rows)) rows")
        case .indexing(let table): return text("Building a temporary index on \(table)")
        case .writing(let table): return text("Writing to \(table)")
        case .other(let step): return text("The step \(step)")
        }
    }
}
