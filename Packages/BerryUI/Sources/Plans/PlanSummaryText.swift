import BerryCore
import Foundation

/// A plan's summary in words: one sentence that can stand alone, and what
/// has to be known with it.
///
/// Every sentence is a string of its own with names and numbers in it, never
/// put together from parts, because the parts change with the grammar of
/// another language.
struct PlanSummaryText: Equatable {
    var headline: String
    var notes: [String] = []
    /// What can be done about it.
    var advice: String?

    /// `engine` is the name of the database engine.
    init(_ summary: PlanSummary, engine: String, bundle: Bundle = berryModuleBundle) {
        func text(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: bundle) }
        switch summary.finding {
        case .readsAgain(let read):
            headline = Self.again(read, text)
        case .buildsTemporaryIndex(let table, let columns):
            headline = text("\(engine) builds a temporary index on \(table) every time this runs.")
            if !columns.isEmpty {
                notes = [text("A permanent index on \(columns.joined(separator: ", ")) may avoid that.")]
            }
        case .readsEveryRow(let read):
            headline = Self.everyRow(read, text)
            if let indexes = Self.wholeIndexes(read, text) { notes.append(indexes) }
            if read.othersSearched == 1 {
                notes.append(text("The other table is searched by index."))
            } else if read.othersSearched > 1 {
                notes.append(text("The other \(read.othersSearched) tables are searched by index."))
            }
        case .readsWholeIndex(let read):
            headline = Self.wholeIndex(read, text)
        case .searchesForExtreme(let table):
            headline = text("Finds the smallest or largest value in \(table).")
            notes = [text("This plan does not say how many rows that reads.")]
        case .readsUnknownPart(let table):
            headline = text("Reads rows of \(table).")
            notes = [text("This plan does not say how many rows that reads.")]
        case .unknownStep(let step):
            headline = text("This plan has a step BerryDB does not know: \(step)")
        case .readsNoTable:
            headline = text("This plan reads no ordinary table.")
        case .searchesEveryTable(let read):
            headline = Self.searched(read, text)
            if read.hasRange { notes.append(text("A range can still cover many rows.")) }
        case .standsOut(let standout):
            let words = PlanStandoutText(standout, text)
            headline = words.headline
            notes = words.notes
        }

        switch summary.earlyEnd {
        case .limit: notes.append(text("A plan does not show whether LIMIT ends this early."))
        case .other: notes.append(text("A plan does not show whether this ends early."))
        case nil: break
        }
        if summary.unmatched.count == 1 {
            notes.append(text("BerryDB could not tell which table \(summary.unmatched[0]) stands for."))
        } else if summary.unmatched.count > 1 {
            let names = summary.unmatched.joined(separator: ", ")
            notes.append(text("BerryDB could not tell which tables these names stand for: \(names)."))
        }
        if summary.hidesTriggers {
            // PostgreSQL adds nothing for the rows it writes.
            if case .standsOut = summary.finding {
                notes.append(text("The estimate leaves out the work of writing the rows and of triggers."))
            } else {
                notes.append(text("Triggers are not part of this plan."))
            }
        }
        switch summary.advice {
        case .indexForCondition:
            advice = text("Fine for a small table. For a large one, an index on a column in WHERE can avoid it.")
        case .indexForRepeatedTable(let table):
            advice = text("An index on a column of \(table) that is compared in WHERE or ON can avoid that.")
        case nil: break
        }
    }

    typealias Lookup = (String.LocalizationValue) -> String

    private static func again(_ read: PlanSummary.ReadAgain, _ text: Lookup) -> String {
        let row = read.forEachRowOf, isCertain = !read.mayStopEarly
        switch read.what {
        case .tables(let names) where names.count == 1:
            let name = names[0]
            guard let row else {
                return isCertain
                    ? text("Reads every row of \(name) again and again while it goes through other tables.")
                    : text("Can read every row of \(name) again and again while it goes through other tables.")
            }
            return isCertain
                ? text("Reads every row of \(name) again for each row it takes from \(row).")
                : text("Can read every row of \(name) again for each row it takes from \(row).")
        case .tables(let names):
            let names = names.joined(separator: ", ")
            guard let row else {
                return isCertain
                    ? text("Reads every row of these tables again and again: \(names).")
                    : text("Can read every row of these tables again and again: \(names).")
            }
            return isCertain
                ? text("For each row it takes from \(row), reads every row of these tables again: \(names).")
                : text("For each row it takes from \(row), can read every row of these tables again: \(names).")
        case .index(let index):
            guard let row else {
                return isCertain
                    ? text("Reads every entry of index \(index) again and again while it goes through other tables.")
                    : text("Can read every entry of index \(index) again and again while it goes through other tables.")
            }
            return isCertain
                ? text("Reads every entry of index \(index) again for each row it takes from \(row).")
                : text("Can read every entry of index \(index) again for each row it takes from \(row).")
        }
    }

    private static func wholeIndexes(_ read: PlanSummary.EveryRow, _ text: Lookup) -> String? {
        let count = read.wholeIndexes.count
        guard let index = read.wholeIndexes.first else { return nil }
        if count == 1 {
            return read.mayStopEarly
                ? text("It can also read every entry of index \(index).") : text("It also reads every entry of index \(index).")
        }
        return read.mayStopEarly
            ? text("It can also read every entry of \(count) indexes.") : text("It also reads every entry of \(count) indexes.")
    }

    private static func everyRow(_ read: PlanSummary.EveryRow, _ text: Lookup) -> String {
        let names = read.names, count = names.count
        if read.mayStopEarly {
            switch count {
            case 1: return text("Can read every row of \(names[0]).")
            case 2: return text("Can read every row of \(names[0]) and \(names[1]).")
            case 3: return text("Can read every row of \(names[0]), \(names[1]) and \(names[2]).")
            // Two names can stand for one table when a name is not known.
            case _ where read.mayRepeatNames: return text("Can read every row in \(count) places.")
            default: return text("Can read every row of \(count) tables.")
            }
        }
        switch count {
        case 1: return text("Reads every row of \(names[0]).")
        case 2: return text("Reads every row of \(names[0]) and \(names[1]).")
        case 3: return text("Reads every row of \(names[0]), \(names[1]) and \(names[2]).")
        case _ where read.mayRepeatNames: return text("Reads every row in \(count) places.")
        default: return text("Reads every row of \(count) tables.")
        }
    }

    private static func wholeIndex(_ read: PlanSummary.WholeIndex, _ text: Lookup) -> String {
        let index = read.index, table = read.table, count = read.others + 1
        if count > 1 {
            return read.mayStopEarly
                ? text("Can read every entry of \(count) indexes.") : text("Reads every entry of \(count) indexes.")
        }
        switch (read.tableRead, read.mayStopEarly) {
        case (.none, false): return text("Reads every entry of index \(index), not \(table) itself.")
        case (.none, true): return text("Can read every entry of index \(index), not \(table) itself.")
        case (.throughIndex, false):
            return text("Reads every entry of index \(index) and the rows of \(table) it points to.")
        case (.throughIndex, true):
            return text("Can read every entry of index \(index) and the rows of \(table) it points to.")
        case (.elsewhere, false): return text("Reads every entry of index \(index) on \(table).")
        case (.elsewhere, true): return text("Can read every entry of index \(index) on \(table).")
        }
    }

    private static func searched(_ read: PlanSummary.SearchedTables, _ text: Lookup) -> String {
        switch (read.hasRange, read.hasVirtualTable) {
        case (true, false): text("Every table is searched by index.")
        case (true, true): text("Every ordinary table is searched by index.")
        case (false, true): text("No ordinary table is read from start to end.")
        case (false, false): text("No table is read from start to end.")
        }
    }
}
