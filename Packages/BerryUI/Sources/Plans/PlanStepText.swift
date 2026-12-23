import BerryCore
import Foundation

/// One step of a plan in the words of the table: what it does, what with,
/// and the step as the engine wrote it.
struct PlanStepText: Equatable {
    var action: String
    var target: String
    var native: String
    /// The same words, and what else is to be known about the step.
    var explanation: [String]
    /// Tells a read from start to end and a search apart without colour.
    var symbolName: String

    /// `showsAlias` adds the plan's own name for a table that the plan reads
    /// more than once.
    init(
        _ step: PlanStep, repeats: PlanRepeats? = nil, showsAlias: Bool = false, bundle: Bundle = berryModuleBundle
    ) {
        native = step.nativeName
        target = step.object.map { object in
            showsAlias && object.kind == .table && object.name.lowercased() != object.planName.lowercased()
                ? "\(object.name) (\(object.planName))" : object.name
        } ?? ""
        symbolName = Self.symbolName(of: step.operation)
        let words = Self.action(of: step) { String(localized: $0, bundle: bundle) }
        // A step that starts over is cheap once and can still take most of
        // the plan. SQLite's words say it themselves.
        action = repeats.map { "\(PlanNumberText.times($0)) × \(words)" } ?? words
        explanation = [action] + Self.explanations(of: step) { String(localized: $0, bundle: bundle) }
    }

    /// What the table has no room for.
    private static func explanations(of step: PlanStep, _ text: Lookup) -> [String] {
        var sentences: [String] = []
        switch step.role {
        case .child, .outer, .inner: break
        case .valueBefore: sentences.append(text("Works a value out once, before it is needed."))
        case .sharedResult(let name): sentences.append(text("Builds \(name), which other steps read."))
        case .expression: sentences.append(text("Works out part of an expression of the step above."))
        }
        if step.measured?.runs == 0 { sentences.append(text("Never ran.")) }
        if step.mayStopEarly, step.measured == nil, step.estimate != nil, step.nativeName != "Sample Scan" {
            sentences.append(text("A step above can end this one early. Its cost is for going on to the end."))
        }
        if step.isTurnedOff {
            sentences.append(text("This kind of step is turned off in the settings of the server, and is used all the same."))
        }
        return sentences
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
        case .notedRows: "tray.and.arrow.down"
        case .remote: "network"
        case .nestedLoop, .hashJoin, .mergeJoin: "arrow.triangle.merge"
        case .hash, .keep: "tray"
        case .aggregate, .window: "sum"
        case .limit: "stop.circle"
        case .append: "plus.square.on.square"
        case .gather: "arrow.triangle.pull"
        case .modify: "pencil"
        case .unknown: "questionmark"
        }
    }

    private typealias Lookup = (String.LocalizationValue) -> String

    private static func action(of step: PlanStep, _ text: Lookup) -> String {
        switch step.operation {
        case .fullScan: return fullRead(step, text)
        case .fullIndexScan: return fullIndexRead(step, text)
        case .filterBuild: return text("Reads every row once to build a filter")
        case .searchWithoutCondition: return text("Reads rows, how many is not stated")
        case .temporaryIndexSeek: return text("Builds a temporary index on every run")
        case .indexSeek:
            switch step.object?.index {
            case .named(let index, _): return text("Finds rows by index \(index)")
            case .primaryKey: return text("Finds rows by primary key")
            default:
                return step.object?.kind == .index
                    ? text("Notes which rows match") : text("Finds rows by index")
            }
        case .virtualTable: return text("Reads what the virtual table gives")
        case .constant:
            return step.nativeName == "Result"
                ? text("Works out values without a table") : text("Takes values written in the statement")
        case .sort:
            if step.nativeName.contains("DISTINCT") { return text("Removes duplicates") }
            return step.nativeName.hasSuffix(" GROUP BY") ? text("Sorts rows to group them") : text("Sorts the rows")
        case .subquery:
            if step.nativeName == "Subquery Scan" { return text("Reads the result of a subquery") }
            let name = step.nativeName.split(separator: " ", maxSplits: 1).last.map(String.init) ?? ""
            return name.hasPrefix("(") ? text("Builds a result that other steps read") : text("Builds the result \(name)")
        case .group: return group(step.nativeName, text)
        case .notedRows: return text("Fetches the matching rows")
        case .nestedLoop: return text("Joins row by row")
        case .hashJoin: return text("Joins in memory")
        case .mergeJoin: return text("Joins two sorted results")
        case .hash: return text("Loads into memory")
        case .window: return text("Works out window functions")
        case .limit: return text("Stops after enough rows")
        case .keep: return text("Keeps rows to give them again")
        case .gather: return text("Takes the rows of parallel workers")
        case .aggregate: return aggregate(step.nativeName, text)
        case .append:
            return step.nativeName == "Recursive Union"
                ? text("Repeats until no new rows come") : text("Puts several results together")
        case .modify, .remote: return write(step.nativeName, text)
        case .unknown: return text("BerryDB does not know this step")
        }
    }

    private static func aggregate(_ native: String, _ text: Lookup) -> String {
        if native == "Unique" { return text("Removes duplicates") }
        if native.contains("SetOp") { return text("Compares the rows of two queries") }
        return native.hasSuffix("GroupAggregate") || native.hasSuffix("HashAggregate")
            || native.hasSuffix("MixedAggregate") || native == "Group"
            ? text("Groups the rows") : text("Puts all rows together into one")
    }

    /// The names of `ModifyTable`, and of steps that an extension or another
    /// server does.
    private static func write(_ native: String, _ text: Lookup) -> String {
        switch native {
        case "Insert": text("Adds rows")
        case "Update": text("Changes rows")
        case "Delete": text("Deletes rows")
        case "Merge": text("Adds, changes or deletes rows")
        case "LockRows": text("Locks the rows")
        case _ where native.hasPrefix("Custom Scan"): text("Reads through an extension")
        case "Foreign Scan", "Async Foreign Scan": text("Reads from another server")
        case _ where native.hasPrefix("Foreign "): text("Writes to another server")
        default: text("BerryDB does not know this step")
        }
    }

    private static func fullRead(_ step: PlanStep, _ text: Lookup) -> String {
        if step.object?.kind == .derived { return text("Reads every row of this result") }
        switch (step.repetition, step.mayStopEarly) {
        case (nil, false): return text("Reads every row")
        case (nil, true): return text("Can read every row")
        case (.forEachRow(let table), false): return text("Reads every row for each row of \(table)")
        case (.forEachRow(let table), true): return text("Can read every row for each row of \(table)")
        case (.manyTimes, false): return text("Reads every row again and again")
        case (.manyTimes, true): return text("Can read every row again and again")
        }
    }

    private static func fullIndexRead(_ step: PlanStep, _ text: Lookup) -> String {
        guard case .named(let index, _) = step.object?.index else {
            return step.object?.kind == .index ? text("Notes the rows of the whole index") : text("Finds rows by index")
        }
        switch (step.repetition != nil, step.mayStopEarly) {
        case (false, false): return text("Reads every entry of index \(index)")
        case (false, true): return text("Can read every entry of index \(index)")
        case (true, false): return text("Reads index \(index) again and again")
        case (true, true): return text("Can read index \(index) again and again")
        }
    }

    /// The steps of SQLite that hold others together. Compared with SQLite
    /// 3.54.0.
    private static func group(_ native: String, _ text: Lookup) -> String {
        switch native {
        // PostgreSQL.
        case "BitmapAnd": return text("Keeps the rows in common")
        case "BitmapOr": return text("Combines the searches")
        case "ProjectSet": return text("Turns lists into rows")
        case "Result": return text("Passes the rows on")
        case "LEFT", "LEFT-MOST SUBQUERY": return text("First part")
        case "RIGHT": return text("Second part")
        case "SETUP": return text("Rows to start with")
        case "RECURSIVE STEP": return text("Repeats until no new rows come")
        case "COMPOUND QUERY": return text("Combines several queries")
        case "UNION ALL": return text("Adds the rows of another query")
        case "UNION USING TEMP B-TREE": return text("Adds the new rows of another query")
        case "INTERSECT USING TEMP B-TREE": return text("Keeps rows that another query has too")
        case "EXCEPT USING TEMP B-TREE": return text("Removes rows that another query has")
        case "MULTI-INDEX OR": return text("Combines several index searches")
        case "CREATE BLOOM FILTER": return text("Builds a filter that skips lookups")
        default: break
        }
        let isAgain = native.hasPrefix("CORRELATED ")
        if native.contains("SCALAR SUBQUERY ") {
            return isAgain ? text("Works out a value again for each row") : text("Works out a value once")
        }
        if native.hasPrefix("REUSE ") { return text("Uses a result again") }
        if native.contains("LIST SUBQUERY ") {
            return isAgain ? text("Builds a list again for each row") : text("Builds a list once")
        }
        if native.hasPrefix("MERGE (") { return text("Merges two sorted results") }
        if native.hasPrefix("RIGHT-JOIN ") { return text("Adds the rows without a match") }
        return native.hasPrefix("INDEX ") ? text("One of the searches") : ""
    }
}
