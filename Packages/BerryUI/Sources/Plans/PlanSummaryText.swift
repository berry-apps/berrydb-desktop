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
            headline = text("\(engine) builds a temporary index on \(table) for this statement.")
            if !columns.isEmpty {
                notes = [text("A permanent index on \(columns.joined(separator: ", ")) may avoid that.")]
            }
        case .readsEveryRow(let table):
            headline = text("Reads every row of \(table).")
            if let rows = summary.rowsToTheEnd, rows.rounded() > 1 {
                notes = [text("The table has about \(PlanNumberText.count(rows)) rows, by the server's estimate.")]
            }
        case .readsEveryEntry(let index, let table):
            headline = text("Reads every entry of index \(index), not \(table) itself.")
        case .readsRowByRow(let read):
            headline = Self.rowByRow(read, text)
            if read.indexes.count == 1 {
                notes.append(text("It also reads index \(read.indexes[0])."))
            } else if read.indexes.count > 1 {
                notes.append(text("It also reads \(read.indexes.count) indexes."))
            }
            if read.othersSearched == 1 {
                notes.append(text("The other table is searched by index."))
            } else if read.othersSearched > 1 {
                notes.append(text("The other \(read.othersSearched) tables are searched by index."))
            }
            // The number is about the table in the headline.
            notes.insert(contentsOf: Self.amount(summary, text), at: summary.rowsToTheEnd == nil ? notes.count : 0)
        case .readsAlongIndex(let read):
            headline = Self.alongIndex(read, text)
            notes = Self.amount(summary, text)
        case .searchesForExtreme(let table):
            headline = text("Finds the smallest or largest value in \(table).")
            notes = [text("A plan does not show how many rows are read.")]
        case .readsUnknownPart(let table):
            headline = text("Reads rows of \(table).")
            notes = Self.amount(summary, text)
        case .unknownStep(let step):
            headline = text("This plan has a step BerryDB does not know: \(step)")
        case .readsNoTable:
            headline = text("This plan reads no ordinary table.")
        case .settledBeforehand:
            headline = text("The server read everything it needs while planning, so no table is left to read.")
        case .findsRows(let search):
            headline = Self.search(search, text)
            if let range = search.range { notes = [text("Searching by \(range) can still cover many rows.")] }
        case .standsOut(let standout):
            let words = PlanStandoutText(standout, text)
            headline = words.headline
            notes = words.notes
        }

        if summary.unmatched.count == 1 {
            notes.append(text("BerryDB could not tell which table \(summary.unmatched[0]) stands for."))
        } else if summary.unmatched.count > 1 {
            let names = summary.unmatched.joined(separator: ", ")
            notes.append(text("BerryDB could not tell which tables these names stand for: \(names)."))
        }
        if !summary.temporaryNamesakes.isEmpty {
            let names = summary.temporaryNamesakes.joined(separator: ", ")
            notes.append(text("A temporary table or view has the same name: \(names)."))
        }
        if summary.hidesTriggers {
            // PostgreSQL adds nothing for the rows it writes.
            if summary.leavesOutWrites {
                notes.append(text("The estimate leaves out the work of writing the rows and of triggers."))
            } else {
                notes.append(text("Triggers are not part of this plan."))
            }
        }
        for caution in summary.cautions {
            let note = switch caution {
            case .convertsValues:
                text("A value is converted before it is compared, which can keep the server from searching an index.")
            case .joinsWithoutCondition:
                text("A join has no condition, so it pairs every row of one side with every row of the other.")
            case .leavesOutFunctions: text("The cost leaves out the work of the functions that the statement calls.")
            }
            notes.append(note)
        }
        if let index = summary.suggestedIndex {
            let columns = index.columns.joined(separator: ", ")
            advice = text("\(engine) suggests an index on \(index.table) (\(columns)). Each index makes writing a little slower.")
        }
        if let column = summary.advice?.column {
            advice = text("Fine for a small table. For a large one, an index on \(column) can avoid it.")
        }
    }

    typealias Lookup = (String.LocalizationValue) -> String

    private static func again(_ read: PlanSummary.ReadAgain, _ text: Lookup) -> String {
        switch (read.what, read.forEachRowOf) {
        case (.table(let name), let row?): text("Reads every row of \(name) again for each row it takes from \(row).")
        case (.table(let name), nil): text("Reads every row of \(name) again and again, for the rows of the steps before.")
        case (.index(let index), let row?): text("Reads every entry of index \(index) again for each row it takes from \(row).")
        case (.index(let index), nil):
            text("Reads every entry of index \(index) again and again, for the rows of the steps before.")
        }
    }

    private static func rowByRow(_ read: PlanSummary.RowByRow, _ text: Lookup) -> String {
        let names = read.names, count = names.count
        switch count {
        case 1: return text("Reads \(names[0]) row by row, without an index.")
        case 2: return text("Reads \(names[0]) and \(names[1]) row by row, without an index.")
        case 3: return text("Reads \(names[0]), \(names[1]) and \(names[2]) row by row, without an index.")
        // Two names can stand for one table when a name is not known.
        case _ where read.mayRepeatNames: return text("Reads row by row in \(count) places, without an index.")
        default: return text("Reads \(count) tables row by row, without an index.")
        }
    }

    /// How much of a table is read, as far as the plan tells.
    private static func amount(_ summary: PlanSummary, _ text: Lookup) -> [String] {
        if let rows = summary.rowsToTheEnd, rows.rounded() > 1 {
            return [text("That is about \(PlanNumberText.count(rows)) rows if it goes on to the end.")]
        }
        return summary.hasEstimates ? [] : [text("A plan does not show how many rows are read.")]
    }

    private static func alongIndex(_ read: PlanSummary.AlongIndex, _ text: Lookup) -> String {
        if read.others > 0 { return text("Reads along \(read.others + 1) indexes.") }
        return read.coversTheRead
            ? text("Reads index \(read.index) of \(read.table).") : text("Reads \(read.table) in the order of index \(read.index).")
    }

    private static func search(_ search: PlanSummary.Search, _ text: Lookup) -> String {
        let names = search.names
        switch names.count {
        case 0: return text("Finds rows by index.")
        case 1:
            switch search.index {
            case .primaryKey: return text("Finds rows of \(names[0]) by primary key.")
            case .named(let index, _): return text("Finds rows of \(names[0]) by index \(index).")
            default: return text("Finds rows of \(names[0]) by index.")
            }
        case 2: return text("Finds rows of \(names[0]) and \(names[1]) by index.")
        case 3: return text("Finds rows of \(names[0]), \(names[1]) and \(names[2]) by index.")
        default: return text("Finds rows by index in \(names.count) places.")
        }
    }
}
