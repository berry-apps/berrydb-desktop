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

    /// `engine` is the name of the database engine.
    init(_ summary: PlanSummary, engine: String, bundle: Bundle = berryModuleBundle) {
        func text(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: bundle) }
        switch summary {
        case .buildsTemporaryIndex(let table, let columns):
            headline = text("\(engine) builds a temporary index on \(table) every time this runs.")
            if !columns.isEmpty {
                notes = [text("A permanent index on \(columns.joined(separator: ", ")) may avoid that.")]
            }
        case .readsEveryRow(let read):
            headline = Self.everyRow(read, text)
            if read.mayStopEarly { notes.append(text("It may stop sooner, for example at a LIMIT.")) }
            if read.othersSearched == 1 {
                notes.append(text("The other table is searched by index."))
            } else if read.othersSearched > 1 {
                notes.append(text("The other \(read.othersSearched) tables are searched by index."))
            }
            if read.unmatched.count == 1 {
                notes.append(text("BerryDB could not tell which table \(read.unmatched[0]) stands for."))
            } else if read.unmatched.count > 1 {
                let names = read.unmatched.joined(separator: ", ")
                notes.append(text("BerryDB could not tell which tables these names stand for: \(names)."))
            }
        case .readsWholeIndex(let read):
            headline = Self.wholeIndex(read, text)
            if read.mayStopEarly { notes = [text("It may stop sooner, for example at a LIMIT.")] }
        case .searchesForExtreme(let table):
            headline = text("Finds the smallest or largest value in \(table).")
            notes = [text("This plan does not say how many rows that reads.")]
        case .unknownStep(let step):
            headline = text("This plan has a step BerryDB does not know: \(step)")
        case .readsNoTable(let hidesTriggers):
            headline = text("This plan reads no ordinary table.")
            if hidesTriggers { notes = [text("Triggers are not part of this plan.")] }
        case .searchesEveryTable(let read):
            headline = Self.searched(read, text)
            if read.hasRange { notes.append(text("A range can still cover many rows.")) }
            if read.hidesTriggers { notes.append(text("Triggers are not part of this plan.")) }
        }
    }

    private typealias Lookup = (String.LocalizationValue) -> String

    private static func everyRow(_ read: PlanSummary.EveryRow, _ text: Lookup) -> String {
        let names = read.names, count = names.count
        if read.mayStopEarly {
            switch count {
            case 1: return text("Can read every row of \(names[0]).")
            case 2: return text("Can read every row of \(names[0]) and \(names[1]).")
            case 3: return text("Can read every row of \(names[0]), \(names[1]) and \(names[2]).")
            // Two names can stand for one table when a name is not known.
            case _ where !read.unmatched.isEmpty: return text("Can read every row in \(count) places.")
            default: return text("Can read every row of \(count) tables.")
            }
        }
        switch count {
        case 1: return text("Reads every row of \(names[0]).")
        case 2: return text("Reads every row of \(names[0]) and \(names[1]).")
        case 3: return text("Reads every row of \(names[0]), \(names[1]) and \(names[2]).")
        case _ where !read.unmatched.isEmpty: return text("Reads every row in \(count) places.")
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
        case (true, false): return text("Every table is searched by index.")
        case (true, true): return text("Every ordinary table is searched by index.")
        case (false, true): return text("No ordinary table is read in full.")
        case (false, false):
            return read.hidesTriggers ? text("This plan reads no table in full.") : text("No table is read in full.")
        }
    }
}
