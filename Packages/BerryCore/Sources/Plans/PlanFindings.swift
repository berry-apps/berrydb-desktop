import BerryDriverKit

/// Something in a plan that can make its statement slow, by one of a few
/// fixed rules. Holds the numbers it rests on, so that a reader can check it.
public struct PlanFinding: Sendable, Equatable {
    public enum Observation: Sendable, Equatable {
        /// Rows of one run, on average where there are several.
        case misestimate(expected: Double, actual: Double, isRepeated: Bool)
        case fullRead(FullRead)
        case spill(Spill)
        /// Milliseconds of all runs, and of the statement.
        case repeats(runs: Double, time: Double, total: Double, isLookup: Bool)
        /// `isKept`: a prepared statement can go on with the plan it has.
        case slowPlanning(planning: Double, running: Double, isKept: Bool)
        /// Milliseconds of the statement in which it was compiled.
        case slowCompiling(compiling: Double, total: Double)
        case serverSuggests(PlanSuggestedIndex)
    }

    /// A table that is gone through for a small part of its rows.
    public struct FullRead: Sendable, Equatable {
        public var table: String
        /// Of all runs together.
        public var read: Double
        public var kept: Double
        public var runs = 1.0
        public var isMeasured: Bool
        /// Whether the read can end before it has seen all of `read`.
        public var isAtMost = false
        /// Whether the table is a collection of documents.
        public var hasDocuments = false
        /// What the statement compares with a constant, and an index that
        /// begins with it could find.
        public var columns: [String] = []
        /// The indexes that begin with one of `columns`, which the server
        /// passed over.
        public var indexes: [String] = []
    }

    /// Work that did not fit in the memory it was given.
    public enum Spill: Sendable, Equatable {
        /// Nil where the server does not tell how much.
        case sort(kilobytes: Double?)
        case hash(parts: Double?)
        case grouping(kilobytes: Double?)
    }

    public var observation: Observation
    /// Nil for what is about the plan as a whole.
    public var step: Int?
    /// 0...1, the part of the time or the cost it is about.
    var weight: Double
}

/// What the rules find in one plan, the most costly first.
public struct PlanFindings: Sendable, Equatable {
    public var list: [PlanFinding]
    /// Whether the plan has numbers to check. Without any, an empty list says
    /// nothing.
    public var hasNumbers: Bool

    public init(list: [PlanFinding] = [], hasNumbers: Bool = false) {
        self.list = list
        self.hasNumbers = hasNumbers
    }

    /// Whether a finding names the columns for an index on `table`, or the
    /// indexes that are there.
    public func suggestsIndex(on table: String?) -> Bool {
        list.contains { finding in
            guard case .fullRead(let read) = finding.observation else { return false }
            return read.table == table && !read.columns.isEmpty
        }
    }

    /// Ten times as many rows as expected, or a tenth.
    private static let largeError = 10.0
    /// Fewer rows cost nothing worth planning for.
    private static let rowsThatMatter = 1_000.0
    private static let largeTable = 10_000.0
    /// A tenth, which is also what MySQL expects of a condition it knows
    /// nothing about, give or take the last digits.
    private static let smallPart = 0.1001
    /// Below it a step contributes little.
    private static let shareThatMatters = 0.1

    /// `tables` has what is known about the tables of `tablesToKnow`, by
    /// step.
    public static func make(
        of graph: PlanGraph, statement: String, tables: [Int: PlanSchema.Table] = [:], driver: DriverID
    ) -> PlanFindings {
        let hasNumbers = graph.steps.contains { $0.estimate != nil || $0.measured != nil }
        guard isWorthChecking(graph) else { return PlanFindings(hasNumbers: hasNumbers) }
        var list = misestimates(in: graph) + spills(in: graph)
        let reads = fullReads(in: graph, statement: statement, tables: tables, driver: driver)
        list += reads
        if let again = repeatedPart(of: graph) {
            // The read of the same table says how often it ran as well.
            let isSaid = reads.contains { read in
                guard let step = read.step, let part = again.step else { return false }
                return graph.isStep(step, within: part)
            }
            if !isSaid { list.append(again) }
        }
        list += preparations(of: graph, driver: driver)
        list += graph.suggestedIndexes.map {
            PlanFinding(observation: .serverSuggests($0), step: nil, weight: min(1, $0.impact / 100))
        }
        let order = list.indices.sorted {
            list[$0].weight == list[$1].weight ? $0 < $1 : list[$0].weight > list[$1].weight
        }
        return PlanFindings(list: order.map { list[$0] }, hasNumbers: hasNumbers)
    }

    /// The steps whose table decides what is found.
    static func tablesToKnow(in graph: PlanGraph) -> [Int] {
        guard isWorthChecking(graph) else { return [] }
        let steps = graph.steps.filter { step in
            step.operation == .fullScan && step.object?.kind == .table && filters(step, in: graph)
                && matters(step.id, in: graph)
        }
        return steps.prefix(4).map(\.id)
    }

    /// False for a statement that takes next to nothing as a whole.
    private static func isWorthChecking(_ graph: PlanGraph) -> Bool {
        guard let weights = graph.weights.weights else {
            if graph.kind == .actual { return (graph.executionTime ?? 0) >= PlanStandout.smallTime }
            return graph.weights == .noNumbers
        }
        guard weights.basis == .time else { return weights.total >= graph.smallCost }
        let total = max(weights.total, graph.executionTime ?? 0)
        return total >= PlanStandout.smallTime || (graph.planningTime ?? 0) >= PlanStandout.smallTime
    }

    /// By its own share. A plan without shares leaves only the rows to go by,
    /// and so does a step without a time, as a sort of MariaDB is.
    private static func matters(_ id: Int, in graph: PlanGraph) -> Bool {
        if graph.weights.weights == nil, let measured = graph.steps[id].measured, measured.time == nil { return true }
        return graph.shares.map { $0[id] >= shareThatMatters } ?? true
    }

    // MARK: Rows that were not expected

    /// One for each place where the count goes wrong first: the steps above
    /// have the error from there.
    private static func misestimates(in graph: PlanGraph) -> [PlanFinding] {
        guard let shares = graph.shares else { return [] }
        let errors = graph.steps.map { error(of: $0, in: graph) }
        // Shares with everything that ran because of the wrong count.
        var affected = Array(repeating: 0.0, count: graph.steps.count)
        var isOrigin = errors.map { $0 != nil }
        let below = graph.sharesWithStepsBelow(shares)
        for step in graph.steps.reversed() where errors[step.id] != nil {
            affected[step.id] += shares[step.id]
            guard let parent = step.parent else { continue }
            if graph.steps[parent].operation == .nestedLoop, step.role == .outer {
                for other in graph.steps where other.parent == parent && other.role == .inner { affected[step.id] += below[other.id] }
            }
            if errors[parent] == errors[step.id] { isOrigin[parent] = false }
        }
        return graph.steps.compactMap { step in
            guard isOrigin[step.id], let measured = step.measured, let estimate = step.estimate else { return nil }
            var weight = affected[step.id], above = step.parent
            while let id = above, errors[id] == errors[step.id] {
                weight += affected[id]
                above = graph.steps[id].parent
            }
            guard weight >= shareThatMatters else { return nil }
            return PlanFinding(
                observation: .misestimate(
                    expected: estimate.rows, actual: measured.rows / measured.runs, isRepeated: measured.runs > graph.processes[step.id]
                ),
                step: step.id, weight: min(1, weight)
            )
        }
    }

    fileprivate enum Direction { case more, fewer }

    fileprivate static func error(of step: PlanStep, in graph: PlanGraph) -> Direction? {
        guard let measured = step.measured, measured.runs > 0, let estimate = step.estimate else { return nil }
        // Rows that are noted in a bitmap are not counted, and a step that
        // writes gives none.
        guard step.operation != .modify, step.nativeName != "BitmapAnd", step.nativeName != "BitmapOr" else { return nil }
        // A merge join goes back in its second input, which counts rows again.
        if step.role == .inner, let parent = step.parent, graph.steps[parent].operation == .mergeJoin { return nil }
        let actual = measured.rows / measured.runs
        // PostgreSQL gives whole rows per run up to version 17, so a count
        // can be off by one half in each.
        guard (abs(actual - estimate.rows) - 0.5) * measured.runs >= rowsThatMatter else { return nil }
        let factor = max(actual, 1) / max(estimate.rows, 1)
        if factor >= largeError { return .more }
        return factor <= 1 / largeError && !graph.canEndEarly(step) ? .fewer : nil
    }

    // MARK: Tables read whole

    private static func filters(_ step: PlanStep, in graph: PlanGraph) -> Bool {
        rowsKept(by: step, in: graph) != nil
    }

    /// The rows of one run that pass the condition; nil without one.
    private static func rowsKept(by step: PlanStep, in graph: PlanGraph) -> Double? {
        let values = PlanStepValues(step.attributes)
        if let measured = step.measured {
            guard measured.runs > 0 else { return nil }
            let rows = measured.rows / measured.runs
            if step.examined != nil { return step.value("filter") == nil ? nil : rows }
            // MariaDB counts the rows before the condition.
            if let part = values.number("r_filtered") { return values["attached_condition"] == nil ? nil : rows * part / 100 }
            return values["Filter"] != nil || values["Predicate"] != nil ? rows : filterAbove(step, in: graph)?.rowsPerRun
        }
        guard let rows = step.estimate?.rows else { return nil }
        if values["Filter"] != nil || values["Predicate"] != nil { return rows }
        if let part = values.number("filtered"), values["attached_condition"] != nil { return rows * part / 100 }
        return filterAbove(step, in: graph)?.rowsPerRun
    }

    /// MySQL has a step of its own for a condition.
    private static func filterAbove(_ step: PlanStep, in graph: PlanGraph) -> PlanStep? {
        step.parent.map { graph.steps[$0] }.flatMap { $0.value("access_type") == "filter" ? $0 : nil }
    }

    private static func fullReads(
        in graph: PlanGraph, statement: String, tables: [Int: PlanSchema.Table], driver: DriverID
    ) -> [PlanFinding] {
        let conditions = PlainSelect.conditionsForAnIndex(of: statement, driver: driver)
        return graph.steps.compactMap { step in
            guard step.operation == .fullScan, let object = step.object, object.kind == .table, matters(step.id, in: graph),
                  let kept = rowsKept(by: step, in: graph),
                  let read = rowsRead(by: step, tables[step.id]) else { return nil }
            // Processes that share a read each go through a part of it.
            let runs = step.measured?.runs ?? step.estimate?.runs ?? 1, processes = graph.processes[step.id]
            let passes = step.nativeName.hasPrefix("Parallel ") ? max(1, runs / processes) : runs
            guard runs > 0, read * runs / passes >= largeTable, kept <= read * smallPart else { return nil }
            var found = PlanFinding.FullRead(
                table: object.name, read: read * runs, kept: kept * runs, runs: passes.rounded(),
                isMeasured: step.measured != nil, isAtMost: step.measured == nil && !step.isCountedWhole, hasDocuments: step.examined != nil
            )
            if let table = tables[step.id] {
                found.columns = columns(of: conditions, in: table, named: object)
                found.indexes = table.indexes.filter { index in
                    index.columns.first.map { found.columns.contains($0.lowercased()) } ?? false
                }.map(\.name)
            }
            return PlanFinding(
                observation: .fullRead(found), step: step.id, weight: graph.shares?[step.id] ?? 1
            )
        }
    }

    /// Of one run; nil where the plan does not tell and the table is not
    /// known.
    private static func rowsRead(by step: PlanStep, _ table: PlanSchema.Table?) -> Double? {
        let values = PlanStepValues(step.attributes)
        if let measured = step.measured {
            guard measured.runs > 0 else { return nil }
            if let examined = step.examined { return examined.documents }
            let rows = measured.rows / measured.runs
            if let removed = values.number("Rows Removed by Filter") { return rows + removed }
            if values["Predicate"] != nil { return values.number("ActualRowsRead").map { $0 / measured.runs } }
            // MySQL and MariaDB count the rows before the condition.
            return values["Filter"] == nil ? rows : nil
        }
        if let read = values.number("EstimatedRowsRead") { return read }
        // The rows that MySQL and MariaDB expect are those before the
        // condition.
        if values["Predicate"] == nil, values["Filter"] == nil { return step.estimate?.rows }
        return table?.rows
    }

    /// The columns that are compared for equality, or else the first one
    /// that is compared at all. In lower case.
    private static func columns(
        of conditions: [PlainSelect.Comparison], in table: PlanSchema.Table, named object: PlanObject
    ) -> [String] {
        let name = object.planName.lowercased()
        let fitting = conditions.filter { condition in
            // A column without a qualifier that two tables have is an error,
            // so the one that has it is meant.
            guard (condition.column.qualifier ?? name) == name else { return false }
            if condition.hasNumber, table.texts.contains(condition.column.name) { return false }
            return table.columns.subtracting(table.notIndexable).contains(condition.column.name)
        }
        let equal = fitting.filter(\.isEquality).map(\.column.name)
        return equal.isEmpty ? fitting.prefix(1).map(\.column.name) : equal
    }

    // MARK: Work on disk

    private static func spills(in graph: PlanGraph) -> [PlanFinding] {
        graph.steps.compactMap { step in
            guard matters(step.id, in: graph) || isBuiltFor(step, in: graph), let spill = Self.spill(of: step) else { return nil }
            return PlanFinding(observation: .spill(spill), step: step.id, weight: graph.shares?[step.id] ?? 1)
        }
    }

    /// The table in memory that a hash join fills is a step of its own, and
    /// the join that reads it back from the disk is the one that takes time.
    private static func isBuiltFor(_ step: PlanStep, in graph: PlanGraph) -> Bool {
        guard step.operation == .hash, let parent = step.parent else { return false }
        return matters(parent, in: graph)
    }

    private static func spill(of step: PlanStep) -> PlanFinding.Spill? {
        guard step.measured != nil else { return nil }
        let values = PlanStepValues(step.attributes)
        if let written = writtenToDisk(by: step) {
            switch step.operation {
            case .sort: return .sort(kilobytes: written)
            case .hashJoin: return .hash(parts: nil)
            case .aggregate: return .grouping(kilobytes: written)
            default: return nil
            }
        }
        switch step.operation {
        // Each pass merges parts that were written to a file.
        case .sort where (values.number("r_sort_passes") ?? 0) > 0: return .sort(kilobytes: nil)
        case .sort where values["usedDisk"] == "true": return .sort(kilobytes: nil)
        case .aggregate where values["usedDisk"] == "true": return .grouping(kilobytes: nil)
        case .sort where values["Sort Space Type"] == "Disk": return .sort(kilobytes: values.number("Sort Space Used"))
        case .hash:
            guard let parts = values.number("Hash Batches"), parts > 1 else { return nil }
            return .hash(parts: parts)
        case .aggregate:
            guard let used = values.number("Disk Usage"), used > 0 else { return nil }
            return .grouping(kilobytes: used)
        default: return nil
        }
    }

    /// The kilobytes that SQL Server warns of, which it counts in pages of 8
    /// kB. It gives the same warning with nothing written.
    private static func writtenToDisk(by step: PlanStep) -> Double? {
        let warnings = step.attributes.first { $0.name == "Warnings" }?.values ?? []
        let details = warnings.first { $0.hasPrefix("SortSpillDetails") || $0.hasPrefix("HashSpillDetails") }
        let word = details?.components(separatedBy: ", ").first { $0.hasPrefix("WritesToTempDb ") }
        let pages = word.flatMap { Double($0.dropFirst("WritesToTempDb ".count)) } ?? 0
        return pages > 0 ? pages * 8 : nil
    }

    // MARK: Parts that run again and again

    /// The deepest part that is started for the rows of another one and takes
    /// half of the time or more.
    private static func repeatedPart(of graph: PlanGraph) -> PlanFinding? {
        guard graph.kind == .actual, let total = graph.executionTime ?? graph.weights.weights?.total, total > 0 else { return nil }
        let step = graph.steps.last { step in
            guard let measured = step.measured, let time = measured.time, let parent = step.parent else { return false }
            let isRepeated = switch step.role {
            case .inner: graph.steps[parent].operation == .nestedLoop
            case .expression: true
            default: false
            }
            return isRepeated && measured.runs >= 10 * graph.processes[step.id] && time >= total / 2
        }
        guard let step, let measured = step.measured, let time = measured.time else { return nil }
        let isLookup = [.indexSeek, .notedRows].contains(step.operation)
        return PlanFinding(
            observation: .repeats(runs: measured.runs.rounded(), time: time, total: total, isLookup: isLookup), step: step.id,
            weight: min(1, time / total)
        )
    }

    // MARK: Before the statement runs

    private static func preparations(of graph: PlanGraph, driver: DriverID) -> [PlanFinding] {
        guard graph.kind == .actual, let running = graph.executionTime else { return [] }
        var list: [PlanFinding] = []
        if let planning = graph.planningTime, planning >= PlanStandout.smallTime, planning > running {
            let weight = planning / (planning + running)
            // https://www.postgresql.org/docs/current/sql-prepare.html#SQL-PREPARE-NOTES
            // and https://learn.microsoft.com/en-us/sql/relational-databases/query-processing-architecture-guide#prepare-and-execute-sql-statements.
            // The documentation of MariaDB does not say what it keeps
            // (https://mariadb.com/kb/en/prepare-statement/).
            let isKept = driver == .postgres || driver == .sqlserver
            list.append(PlanFinding(
                observation: .slowPlanning(planning: planning, running: running, isKept: isKept), step: nil, weight: weight
            ))
        }
        // Every process compiles for itself, side by side with the others.
        let compiling = (graph.compileTime ?? 0) / (graph.processes.max() ?? 1)
        if compiling >= PlanStandout.smallTime, compiling > running / 2 {
            list.append(PlanFinding(
                observation: .slowCompiling(compiling: compiling, total: running), step: nil, weight: min(1, compiling / running)
            ))
        }
        return list
    }
}

extension PlanStep {
    fileprivate var rowsPerRun: Double? {
        guard let measured else { return estimate?.rows }
        return measured.runs > 0 ? measured.rows / measured.runs : nil
    }
}

extension PlanGraph {
    /// The steps that gave at least ten times as many rows as expected, or as
    /// few, where the rows are enough to matter.
    public var stepsFarFromExpected: Set<Int> {
        Set(steps.lazy.filter { PlanFindings.error(of: $0, in: self) != nil }.map(\.id))
    }

    fileprivate func isStep(_ id: Int, within ancestor: Int) -> Bool {
        var step: Int? = id
        while let current = step {
            if current == ancestor { return true }
            step = steps[current].parent
        }
        return false
    }

    /// By step, 0...1. Where the server does not say how the time is divided,
    /// what each step took beyond the steps right below it.
    fileprivate var shares: [Double]? {
        if let sharesRead { return sharesRead }
        if let weights = weights.weights { return weights.shares }
        guard kind == .actual, let total = executionTime, total > 0 else { return nil }
        var own = steps.map { $0.measured?.time ?? 0 }
        for step in steps { if let parent = step.parent { own[parent] -= step.measured?.time ?? 0 } }
        return own.map { min(1, max(0, $0 / total)) }
    }

    /// By the documents each step looked at. MongoDB takes the time of a stage
    /// only now and then, so it says less about where the work was. A step
    /// that reads nothing itself, such as a sort, always counts.
    private var sharesRead: [Double]? {
        guard steps.contains(where: { $0.examined != nil }) else { return nil }
        let all: Double = steps.compactMap { $0.examined?.documents }.reduce(0, +)
        return steps.map { step in
            guard let documents = step.examined?.documents else { return 1 }
            return all > 0 ? documents / all : 0
        }
    }

    fileprivate func sharesWithStepsBelow(_ own: [Double]) -> [Double] {
        var shares = own
        for step in steps.reversed() {
            if let parent = step.parent { shares[parent] += shares[step.id] }
        }
        return shares
    }

    /// Whether something above can have stopped `step` before it gave all of
    /// its rows, as far as the kinds of the steps tell. In doubt it can.
    fileprivate func canEndEarly(_ step: PlanStep) -> Bool {
        if step.mayStopEarly && !step.isWholeUnlessEmpty { return true }
        var child = step
        while let id = child.parent {
            let parent = steps[id]
            guard child.role == .child || child.role == .outer || child.role == .inner else { return true }
            // An input without rows can end the one beside it.
            let isEmptyBeside = steps.contains { $0.parent == id && $0.id != child.id && ($0.measured?.rows ?? 0) == 0 }
            if isEmptyBeside, parent.operation != .append { return true }
            switch parent.operation {
            // These take all of it before they give the first row.
            case .sort, .hash, .modify: return false
            case .hashJoin, .nestedLoop, .aggregate, .append, .gather, .group, .subquery, .keep: break
            default: return true
            }
            let kind = (parent.value("Join Type") ?? "") + parent.nativeName.lowercased()
            if ["Semi", "Anti", "semi", "anti"].contains(where: kind.contains) || parent.value("Inner Unique") == "true" { return true }
            child = parent
        }
        return false
    }
}
