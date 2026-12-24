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
        // On other servers nothing is known about it.
        if !step.isCountedWhole, step.measured == nil, step.value("Total Cost") != nil, step.nativeName != "Sample Scan" {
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
        case .constant, .settled: "number"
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
        case .filterBuild: return text("Builds a filter from its rows")
        case .searchWithoutCondition: return text("Reads rows, how many is not stated")
        case .temporaryIndexSeek:
            return step.condition.map { text("Finds rows by \($0) in a temporary index") } ?? text("Finds rows in a temporary index")
        case .indexSeek: return search(step, text)
        case .virtualTable: return text("Reads what the virtual table gives")
        case .constant:
            return ["Result", "No tables used"].contains(step.nativeName)
                || step.nativeName == "Constant Scan" && step.value("Values") == nil
                ? text("Works out values without a table") : text("Takes values written in the statement")
        case .settled: return text("Has its rows before the steps run")
        case .sort:
            if step.nativeName.uppercased().contains("DISTINCT") { return text("Removes duplicates") }
            return step.nativeName.hasSuffix(" GROUP BY") ? text("Sorts rows to group them") : text("Sorts the rows")
        case .subquery:
            if step.nativeName == "Subquery Scan" { return text("Reads the result of a subquery") }
            // `CO-ROUTINE x` and `MATERIALIZE x` of SQLite.
            let words = step.nativeName.split(separator: " ", maxSplits: 1).map(String.init)
            guard words.count == 2, words[0] == words[0].uppercased(), !words[1].hasPrefix("(") else {
                return text("Builds a result that other steps read")
            }
            return text("Builds the result \(words[1])")
        case .group: return showplanGroup(step, text) ?? group(step.nativeName, text)
        case .notedRows: return text("Fetches the matching rows")
        case .nestedLoop: return text("Joins row by row")
        case .hashJoin:
            return step.nativeName.hasPrefix("Adaptive Join") ? text("Joins, in a way chosen while it runs") : text("Joins in memory")
        case .mergeJoin: return text("Joins two sorted results")
        case .hash: return text("Loads into memory")
        case .window: return text("Works out window functions")
        case .limit: return text("Stops after enough rows")
        case .keep: return text("Keeps rows to give them again")
        case .gather: return text("Takes the rows of parallel workers")
        case .aggregate: return aggregate(step, text)
        case .append:
            return ["Recursive Union", "recursive_union"].contains(step.nativeName)
                ? text("Repeats until no new rows come") : text("Puts several results together")
        case .modify, .remote: return write(step.nativeName, text)
        case .unknown: return text("BerryDB does not know this step")
        }
    }

    private static func aggregate(_ step: PlanStep, _ text: Lookup) -> String {
        let native = step.nativeName
        if native == "Unique" || native.contains("Distinct") { return text("Removes duplicates") }
        if native.contains("SetOp") || native.hasPrefix("Except ") || native.hasPrefix("Intersect ") {
            return text("Compares the rows of two queries")
        }
        return native.hasSuffix("GroupAggregate") || native.hasSuffix("HashAggregate")
            || native.hasSuffix("MixedAggregate") || native == "Group" || native.hasPrefix("Group aggregate")
            || native == "Aggregate using temporary table" || native == "grouping_operation"
            || step.value("GroupBy") != nil || native.hasPrefix("Hash Match")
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
        // MySQL names the table as well.
        case _ where native.hasPrefix("Insert "): text("Adds rows")
        case _ where native.hasPrefix("Update "): text("Changes rows")
        case _ where native.hasPrefix("Delete "): text("Deletes rows")
        // It deletes the row that has the same key.
        case _ where native.hasPrefix("Replace"): text("Adds, changes or deletes rows")
        // SQL Server names what it writes to first.
        case "Remote Insert", "Remote Update", "Remote Delete": text("Writes to another server")
        case _ where native.hasPrefix("Remote "): text("Reads from another server")
        case _ where native.hasSuffix(" Insert"): text("Adds rows")
        case _ where native.hasSuffix(" Update"): text("Changes rows")
        case _ where native.hasSuffix(" Delete"): text("Deletes rows")
        case _ where native.hasSuffix(" Merge"): text("Adds, changes or deletes rows")
        default: text("BerryDB does not know this step")
        }
    }

    /// The condition comes before the index, since it tells more and the end
    /// of a long text is cut off.
    private static func search(_ step: PlanStep, _ text: Lookup) -> String {
        // Other servers give the condition as an attribute, which the details
        // beside the table show.
        switch (step.object?.index, step.attributes.isEmpty ? step.condition : nil) {
        case (.primaryKey, let condition?): text("Finds rows by primary key (\(condition))")
        case (.primaryKey, nil): text("Finds rows by primary key")
        case (.named(let index, _), let condition?): text("Finds rows by \(condition) in index \(index)")
        case (.named(let index, _), nil): text("Finds rows by index \(index)")
        default: step.object?.kind == .index ? text("Notes which rows match") : text("Finds rows by index")
        }
    }

    private static func fullRead(_ step: PlanStep, _ text: Lookup) -> String {
        if step.object?.kind == .derived { return text("Reads this result") }
        if step.value("Storage") == "ColumnStore" { return text("Reads the columns it needs") }
        if step.nativeName.hasPrefix("Count rows ") { return text("Counts the rows") }
        if !step.isCountedWhole {
            return step.repetition == nil
                ? text("Reads row by row, without an index") : text("Reads row by row again and again")
        }
        switch step.repetition {
        case nil: return text("Reads every row")
        case .forEachRow(let table): return text("Reads every row for each row from \(table)")
        case .manyTimes: return text("Reads every row again and again")
        }
    }

    private static func fullIndexRead(_ step: PlanStep, _ text: Lookup) -> String {
        if step.value("Storage") == "ColumnStore" { return text("Reads the columns it needs") }
        guard case .named(let index, let covers) = step.object?.index else {
            return step.object?.kind == .index ? text("Notes the rows of the whole index") : text("Reads along an index")
        }
        if !step.isCountedWhole {
            if step.repetition != nil { return text("Reads index \(index) again and again") }
            return covers ? text("Reads index \(index)") : text("Reads in the order of index \(index)")
        }
        return step.repetition == nil
            ? text("Reads every entry of index \(index)") : text("Reads every entry of index \(index) again and again")
    }

    /// The operators of SQL Server that neither read nor join; nil on other
    /// servers.
    private static func showplanGroup(_ step: PlanStep, _ text: Lookup) -> String? {
        if step.value("StatementText") != nil { return text("One of the statements") }
        return switch step.value("PhysicalOp") {
        case "Compute Scalar", "UDX": text("Works out values")
        case "Filter": text("Keeps the rows that match")
        case "Assert", "Foreign Key References Check": text("Checks the rows")
        case "Bitmap": text("Builds a filter from its rows")
        case "Parallelism": text("Shares the rows out to parallel workers")
        case "Segment": text("Marks where a new group begins")
        case "Sequence": text("Runs its steps one after the other")
        case "Split", "Collapse": text("Prepares the changes")
        case "Merge Interval": text("Puts overlapping ranges together")
        case "Switch": text("Takes one of its inputs")
        case "Inserted Scan", "Deleted Scan": text("Reads the changed rows")
        case "Log Row Scan", "Parameter Table Scan": text("Reads this result")
        case "Table-valued function": text("Runs the function")
        default: nil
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
        case "RECURSIVE STEP": return text("Repeats for new rows")
        case "COMPOUND QUERY": return text("Combines several queries")
        case "UNION ALL": return text("Adds the rows of another query")
        case "UNION USING TEMP B-TREE": return text("Adds the new rows of another query")
        case "INTERSECT USING TEMP B-TREE": return text("Keeps rows that another query has too")
        case "EXCEPT USING TEMP B-TREE": return text("Removes rows that another query has")
        case "MULTI-INDEX OR": return text("Combines several index searches")
        case "CREATE BLOOM FILTER": return text("Builds a filter that skips lookups")
        // MySQL and MariaDB.
        case "temporary_table": return text("Collects the rows in a temporary table")
        case "duplicates_removal", "duplicate_removal": return text("Removes duplicates")
        case _ where native.hasPrefix("Filter: "): return text("Keeps the rows that match")
        case _ where native.hasPrefix("Remove duplicate"): return text("Removes duplicates")
        case _ where native.hasPrefix("Deduplicate rows"): return text("Combines several index searches")
        case _ where native.hasPrefix("Intersect rows"): return text("Keeps the rows in common")
        case _ where native.hasPrefix("Stream results"), _ where native.hasPrefix("Invalidate materialized"):
            return text("Passes the rows on")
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
