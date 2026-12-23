import BerryCore
import Foundation

/// One step of a plan in the words of the table: what it does, what with,
/// and the step as the engine wrote it.
struct PlanStepText: Equatable {
    var action: String
    var target: String
    var native: String
    /// Tells a read from start to end and a search apart without colour.
    var symbolName: String

    /// `showsAlias` adds the plan's own name for a table that the plan reads
    /// more than once.
    init(_ step: PlanStep, showsAlias: Bool = false, bundle: Bundle = berryModuleBundle) {
        native = step.nativeName
        target = step.object.map { object in
            showsAlias && object.kind == .table && object.name.lowercased() != object.planName.lowercased()
                ? "\(object.name) (\(object.planName))" : object.name
        } ?? ""
        symbolName = Self.symbolName(of: step.operation)
        action = Self.action(of: step) { String(localized: $0, bundle: bundle) }
    }

    private static func symbolName(of operation: PlanOperation) -> String {
        switch operation {
        case .fullScan, .fullIndexScan, .filterBuild: "text.justify"
        case .indexSeek, .searchWithoutCondition: "magnifyingglass"
        case .temporaryIndexSeek: "hammer"
        case .virtualTable: "puzzlepiece"
        case .sort: "arrow.up.arrow.down"
        case .constant: "number"
        case .subquery: "square.stack"
        case .group: "arrow.triangle.branch"
        case .notedRows, .remote, .nestedLoop, .hashJoin, .mergeJoin, .hash, .aggregate, .window, .limit, .keep,
            .append, .gather, .modify, .unknown:
            "questionmark"
        }
    }

    private typealias Lookup = (String.LocalizationValue) -> String

    private static func action(of step: PlanStep, _ text: Lookup) -> String {
        switch step.operation {
        case .fullScan: return fullRead(step, text)
        case .fullIndexScan: return fullIndexRead(step, text)
        case .filterBuild: return text("Builds a filter from its rows")
        case .searchWithoutCondition: return text("Reads rows, how many is not stated")
        case .temporaryIndexSeek:
            return step.condition.map { text("Finds rows by \($0) in a temporary index") } ?? text("Finds rows in a temporary index")
        case .indexSeek: return search(step, text)
        case .virtualTable: return text("Reads what the virtual table gives")
        case .constant: return text("Takes values written in the statement")
        case .sort:
            if step.nativeName.contains("DISTINCT") { return text("Removes duplicates") }
            return step.nativeName.hasSuffix(" GROUP BY") ? text("Sorts rows to group them") : text("Sorts the rows")
        case .subquery:
            let name = step.nativeName.split(separator: " ", maxSplits: 1).last.map(String.init) ?? ""
            return name.hasPrefix("(") ? text("Builds a result that other steps read") : text("Builds the result \(name)")
        case .group: return group(step.nativeName, text)
        case .notedRows, .remote, .nestedLoop, .hashJoin, .mergeJoin, .hash, .aggregate, .window, .limit, .keep,
            .append, .gather, .modify:
            return ""
        case .unknown: return text("BerryDB does not know this step")
        }
    }

    /// The condition comes before the index, since it tells more and the end
    /// of a long text is cut off.
    private static func search(_ step: PlanStep, _ text: Lookup) -> String {
        switch (step.object?.index, step.condition) {
        case (.primaryKey, let condition?): text("Finds rows by primary key (\(condition))")
        case (.primaryKey, nil): text("Finds rows by primary key")
        case (.named(let index, _), let condition?): text("Finds rows by \(condition) in index \(index)")
        case (.named(let index, _), nil): text("Finds rows by index \(index)")
        default: text("Finds rows by index")
        }
    }

    private static func fullRead(_ step: PlanStep, _ text: Lookup) -> String {
        if step.object?.kind == .derived { return text("Reads this result") }
        if step.mayStopEarly { return text("Reads row by row, without an index") }
        switch step.repetition {
        case nil: return text("Reads every row")
        case .forEachRow(let table): return text("Reads every row for each row from \(table)")
        case .manyTimes: return text("Reads every row again and again")
        }
    }

    private static func fullIndexRead(_ step: PlanStep, _ text: Lookup) -> String {
        guard case .named(let index, let covers) = step.object?.index else { return text("Reads along an index") }
        if step.mayStopEarly { return covers ? text("Reads index \(index)") : text("Reads in the order of index \(index)") }
        return step.repetition == nil
            ? text("Reads every entry of index \(index)") : text("Reads every entry of index \(index) again and again")
    }

    /// The steps of SQLite that hold others together. Compared with SQLite
    /// 3.54.0.
    private static func group(_ native: String, _ text: Lookup) -> String {
        switch native {
        case "LEFT", "LEFT-MOST SUBQUERY": return text("First part")
        case "RIGHT": return text("Second part")
        case "SETUP": return text("Rows to start with")
        case "RECURSIVE STEP": return text("Repeats for new rows")
        case "COMPOUND QUERY": return text("Combines several queries")
        case "UNION ALL": return text("Adds the rows of another query")
        case "UNION USING TEMP B-TREE": return text("Adds the new rows of another query")
        case "INTERSECT USING TEMP B-TREE": return text("Keeps rows that another query has too")
        case "EXCEPT USING TEMP B-TREE": return text("Removes rows that another query has")
        case "MULTI-INDEX OR": return text("Combines several index searches")
        case "CREATE BLOOM FILTER": return text("Builds a filter that skips lookups")
        default: break
        }
        let isCorrelated = native.hasPrefix("CORRELATED ")
        if native.contains("SCALAR SUBQUERY ") {
            return isCorrelated ? text("Works out a value that depends on other rows") : text("Works out a value")
        }
        if native.hasPrefix("REUSE ") { return text("Uses a result again") }
        if native.contains("LIST SUBQUERY ") {
            return isCorrelated ? text("Builds a list that depends on other rows") : text("Builds a list")
        }
        if native.hasPrefix("MERGE (") { return text("Merges two sorted results") }
        if native.hasPrefix("RIGHT-JOIN ") { return text("Adds the rows without a match") }
        return native.hasPrefix("INDEX ") ? text("One of the searches") : ""
    }
}
