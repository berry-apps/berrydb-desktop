import BerryDriverKit

/// Reads the plan that SQL Server answers under `SET SHOWPLAN_XML ON`, and
/// under `SET STATISTICS XML ON` behind the rows of a statement that ran. The
/// operators are described at
/// https://learn.microsoft.com/en-us/sql/relational-databases/showplan-logical-and-physical-operators-reference.
enum SQLServerPlanReader {
    /// About what reading 130 pages of 8 kB in a row costs: 0.003125 for the
    /// first and 0.00074 for each other one (observed on SQL Server 2022 and
    /// 2025).
    private static let smallCost = 0.1

    static func read(_ plan: RawPlan) -> PlanReading {
        do {
            let document = try ShowplanDocument(plan), graph = try graph(of: document)
            return graph.steps.isEmpty ? .noSteps : .plan(graph, summary(of: graph, document))
        } catch {
            return .unreadable(error)
        }
    }

    /// Without a step for a statement such as `SELECT 1`, of which the server
    /// says that it has no query.
    private static func graph(of document: ShowplanDocument) throws(PlanReadFailure) -> PlanGraph {
        let planned = Set(document.operators.map(\.statement))
        // Also a single one can stand behind an IF or in a loop.
        let runsOthers = planned.count > 1 || planned.contains { document.statements[$0].isNested }
        var tree = SQLServerPlanTree()
        for (id, step) in document.operators.enumerated() {
            if runsOthers, id == 0 || step.statement != document.operators[id - 1].statement {
                tree.add(document.statements[step.statement])
            }
            try tree.add(step)
        }
        try PlanReadFailure.checkCancellation()
        // The steps do not tell a sample from the whole table.
        let isSampled = document.statements.contains { $0.text.range(of: "tablesample", options: .caseInsensitive) != nil }
        tree.markReads(isSampled: isSampled)
        tree.readCounters()
        var graph = PlanGraph(
            kind: .estimated, steps: tree.steps, weights: runsOthers ? .severalStatements : tree.weigh(),
            attributes: runsOthers ? [] : planned.flatMap { document.statements[$0].attributes }
        )
        graph.smallCost = smallCost
        if !runsOthers, tree.steps.contains(where: { $0.measured != nil }) { tree.addMeasured(to: &graph) }
        // Of several statements, which ones run is not known.
        if !runsOthers { graph.suggestedIndexes = document.statements.flatMap(\.suggestedIndexes) }
        return graph
    }

    private static func summary(of graph: PlanGraph, _ document: ShowplanDocument) -> PlanSummary {
        var summary = PlanSummary.make(ofNumbersIn: graph, countsWrites: true)
        // Their plans come apart from this one.
        if graph.kind == .actual { summary.hidesTriggers = graph.steps.contains { $0.operation == .modify } }
        if document.statements.contains(where: \.mayLoseAnIndex) { summary.cautions.append(.convertsValues) }
        if document.operators.contains(where: { $0.warnings.contains("NoJoinPredicate") }) {
            summary.cautions.append(.joinsWithoutCondition)
        }
        guard graph.weights != .severalStatements else { return summary }
        // A function without a query of its own has no steps.
        if document.statements.count > 1 { summary.cautions.append(.leavesOutFunctions) }
        return summary
    }
}

private struct SQLServerPlanTree {
    private(set) var steps: [PlanStep] = []
    private var operators: [ShowplanDocument.Operator?] = []
    private var children: [[Int]] = []
    /// The step that stands for the statement; nil in a plan of one.
    private var statement: Int?
    /// By operator of the document.
    private var ids: [Int] = []

    /// A statement among several, above its steps.
    mutating func add(_ statement: ShowplanDocument.Statement) {
        self.statement = steps.count
        steps.append(PlanStep(
            id: steps.count, parent: nil, depth: 0, operation: .group, nativeName: statement.type,
            attributes: [PlanAttribute(name: "StatementText", values: [statement.text])] + statement.attributes
        ))
        operators.append(nil)
        children.append([])
    }

    mutating func add(_ source: ShowplanDocument.Operator) throws(PlanReadFailure) {
        guard let physical = source["PhysicalOp"] else { throw .missing("PhysicalOp") }
        guard let logical = source["LogicalOp"] else { throw .missing("LogicalOp") }
        func number(_ name: String) throws(PlanReadFailure) -> Double {
            guard let number = source[name].flatMap(Double.init), number.isFinite, number >= 0 else { throw .missing(name) }
            return number
        }
        let id = steps.count, parent = source.parent.map { ids[$0] } ?? statement
        // The cost is of all runs, unlike the rows.
        let estimate = PlanEstimate(
            rows: try number("EstimateRows"), cost: try number("EstimatedTotalSubtreeCost"), startupCost: 0,
            runs: try 1 + number("EstimateRebinds") + number("EstimateRewinds"), costIsOfAllRuns: true
        )
        let operation = Self.operation(source, physical, logical)
        steps.append(PlanStep(
            id: id, parent: parent, depth: parent.map { steps[$0].depth + 1 } ?? 0, operation: operation,
            // `Clustered Index Update (Update)` says it twice.
            nativeName: physical.hasSuffix(logical) ? physical : "\(physical) (\(logical))",
            object: Self.object(source, operation), condition: source.sections.first { $0.name == "SeekPredicates" }?.values.first,
            role: role(below: parent), estimate: estimate, attributes: Self.attributes(source)
        ))
        ids.append(id)
        operators.append(source)
        children.append([])
        if let parent { children[parent].append(id) }
    }

    /// The first input of a join is the one that is read first.
    private func role(below parent: Int?) -> PlanStepRole {
        guard let parent, [.nestedLoop, .hashJoin, .mergeJoin].contains(steps[parent].operation) else { return .child }
        return children[parent].isEmpty ? .outer : .inner
    }

    private static func attributes(_ source: ShowplanDocument.Operator) -> [PlanAttribute] {
        var attributes = ShowplanDocument.attributes(source.attributes) + ShowplanDocument.attributes(source.details)
        let indexes = source.objects.compactMap { $0["Index"] }
        if !indexes.isEmpty { attributes.append(PlanAttribute(name: "Index", values: indexes)) }
        attributes += source.sections
        if !source.warnings.isEmpty { attributes.append(PlanAttribute(name: "Warnings", values: source.warnings)) }
        if !source.output.isEmpty { attributes.append(PlanAttribute(name: "Output", values: source.output)) }
        return attributes
    }

    private static func object(_ source: ShowplanDocument.Operator, _ operation: PlanOperation) -> PlanObject? {
        // A sort or a spool can name the work table it fills.
        guard ![.sort, .keep, .temporaryIndexSeek, .hashJoin, .aggregate].contains(operation),
              let object = source.objects.first, let table = object["Table"] else { return nil }
        return PlanObject(
            // A variable has no schema, and the result of a function has.
            kind: object["Schema"] == nil || source["PhysicalOp"] == "Table-valued function" ? .derived : .table,
            schema: object["Schema"], name: table, planName: object["Alias"] ?? table,
            index: object["Index"].map { .named($0, coversTheRead: object["IndexKind"] == "NonClustered") }
        )
    }

    private static func operation(
        _ source: ShowplanDocument.Operator, _ physical: String, _ logical: String
    ) -> PlanOperation {
        switch physical {
        case "Table Scan", "Clustered Index Scan", "Columnstore Index Scan", "Extensible Column Store Scan": return .fullScan
        case "Index Scan": return .fullIndexScan
        case "Index Seek", "Clustered Index Seek": return source.isOn("Lookup") ? .notedRows : .indexSeek
        case "Key Lookup", "RID Lookup": return .notedRows
        case "Constant Scan": return .constant
        case "Nested Loops", "Apply": return .nestedLoop
        case "Adaptive Join": return .hashJoin
        case "Hash Match":
            return logical.hasSuffix(" Join") ? .hashJoin : logical == "Union" ? .append : .aggregate
        case "Merge Join": return ["Concatenation", "Union"].contains(logical) ? .append : .mergeJoin
        case "Stream Aggregate": return .aggregate
        case "Window Aggregate", "Window Spool", "Sequence Project", "Rank": return .window
        case "Sort": return .sort
        case "Top": return .limit
        case "Concatenation": return .append
        case "Table Spool", "Row Count Spool": return .keep
        case "Index Spool": return source.has("SeekPredicates") ? .temporaryIndexSeek : .keep
        case "Parallelism": return logical == "Gather Streams" ? .gather : .group
        case "Batch Hash Table Build": return .hash
        case _ where physical.hasPrefix("Remote "): return .remote
        case _ where groups.contains(physical): return .group
        case _ where [" Insert", " Update", " Delete", " Merge"].contains(where: { (" " + physical).hasSuffix($0) }):
            return .modify
        default: return .unknown
        }
    }

    private static let groups: Set<String> = [
        "Assert", "Bitmap", "Collapse", "Compute Scalar", "Deleted Scan", "Filter", "Foreign Key References Check",
        "Inserted Scan", "Log Row Scan", "Merge Interval", "Parameter Table Scan", "Segment", "Sequence", "Split",
        "Switch", "Table-valued function", "UDX",
    ]

    // MARK: What was measured

    /// Fills in what the threads counted, once every operator is there.
    ///
    /// An operator on the inner side of a nested loop is started anew for each
    /// row, by whichever thread has it. Otherwise all threads work on one run
    /// together: a scan by ten threads is one read of the table. An exchange
    /// starts its threads together, so below it the threads count the same
    /// runs.
    mutating func readCounters() {
        var isSearched = Array(repeating: false, count: steps.count)
        for id in steps.indices {
            guard let source = operators[id] else { continue }
            if let parent = steps[id].parent, let above = operators[parent] {
                let isInner = steps[parent].operation == .nestedLoop && steps[id].role == .inner
                isSearched[id] = isInner || isSearched[parent] && above["PhysicalOp"] != "Parallelism"
            }
            guard !source.counters.isEmpty else { continue }
            func counts(_ name: String) -> [Double] { source.counters.compactMap { $0[name].flatMap(Double.init) } }
            let runs = counts("ActualExecutions")
            steps[id].measured = PlanMeasurement(
                rows: counts("ActualRows").reduce(0, +), runs: isSearched[id] ? runs.reduce(0, +) : runs.max() ?? 0,
                time: counts("ActualElapsedms").max()
            )
            for name in ["ActualRows", "ActualRowsRead", "ActualExecutions"] {
                let counted = counts(name)
                guard !counted.isEmpty else { continue }
                let total = counted.reduce(0, +)
                steps[id].attributes.append(PlanAttribute(name: name, values: [total.formatted(.number.grouping(.never))]))
            }
            if let mode = source.counters.lazy.compactMap({ $0["ActualExecutionMode"] }).first {
                steps[id].attributes.append(PlanAttribute(name: "ActualExecutionMode", values: [mode]))
            }
        }
        // In batch mode an operator counts only its own time (observed on SQL
        // Server 2022), and in row mode that of the operators below as well.
        for id in steps.indices.reversed() where steps[id].value("ActualExecutionMode") == "Batch" {
            let below = children[id].reduce(0) { $0 + (steps[$1].measured?.time ?? 0) }
            steps[id].measured?.time? += below
        }
    }

    func addMeasured(to graph: inout PlanGraph) {
        graph.kind = .actual
        let values = PlanStepValues(graph.attributes)
        // Threads that work side by side also wait for each other, and the
        // server counts that as time of the operator that waits.
        let isParallel = operators.contains { ($0?.counters.count ?? 0) > 1 }
        graph.weights = isParallel ? .noNumbers : PlanGraph.weigh(timesOf: steps)
        graph.executionTime = values.number("ElapsedTime") ?? 0
        // A plan that was kept says how long it took to make at the time.
        if values["RetrievedFromCache"] == nil { graph.planningTime = values.number("CompileTime") }
    }

    // MARK: Cost

    /// The cost of an operator is for all of its runs and includes the
    /// operators below, so each one's own part is what is left.
    func weigh() -> PlanWeighing {
        var values = steps.map { $0.estimate?.cost ?? 0 }
        for id in steps.indices.reversed() {
            // One that takes over the rows of a recursive query can state
            // less than the operators below it.
            values[id] = max(values[id], children[id].reduce(0) { $0 + values[$1] })
        }
        let charges = steps.map { step in step.parent.map { [PlanCharge(payer: $0, amount: values[step.id])] } ?? [] }
        return PlanWeights(basis: .cost, values: values, charges: charges).map(PlanWeighing.weighed) ?? .noNumbers
    }

    // MARK: Whole reads

    /// Whether an operator is started, and whether what it gives is taken to
    /// the end.
    private struct Demand {
        enum Start { case always, unlessEmpty, unknown }

        var start = Start.unknown
        var isTakenWhole = false
    }

    /// Marks the reads that go on to the end. The plan does not state it, so
    /// only operators that are known to take all of their input count, and
    /// the others leave it open.
    mutating func markReads(isSampled: Bool) {
        var demands = Array(repeating: Demand(), count: steps.count)
        for id in steps.indices {
            guard let source = operators[id] else { continue }
            // Of several statements, which ones run is not known.
            if source.parent == nil { demands[id] = Demand(start: statement == nil ? .always : .unknown, isTakenWhole: true) }
            for (position, child) in children[id].enumerated() {
                demands[child] = Self.demand(of: source, steps[id], on: position, demands[id])
            }
            guard [.fullScan, .fullIndexScan].contains(steps[id].operation) else { continue }
            // A condition on partitions leaves some out, fewer rows than
            // there are can be all that is asked for, and a columnstore
            // passes over groups of rows.
            let rows = source["EstimateRows"], hasGoal = source["EstimateRowsWithoutRowGoal"] ?? rows != rows
            let isWhole = !isSampled && demands[id].isTakenWhole && !hasGoal && !source.has("SeekPredicates")
                && source["Storage"] != "ColumnStore"
            steps[id].mayStopEarly = !isWhole || demands[id].start != .always
            steps[id].isWholeUnlessEmpty = isWhole && demands[id].start == .unlessEmpty
            // The rows of a clustered index are the table itself, so what it
            // is read for is their order.
            if steps[id].operation == .fullScan, !steps[id].isCountedWhole, source.isOn("Ordered"),
               steps[id].object?.index != nil { steps[id].operation = .fullIndexScan }
        }
    }

    private static func demand(
        of source: ShowplanDocument.Operator, _ step: PlanStep, on input: Int, _ above: Demand
    ) -> Demand {
        /// Takes all of it before the first row, or for its own work.
        let all = Demand(start: above.start, isTakenWhole: true)
        switch step.operation {
        case .sort, .modify: return all
        case .aggregate:
            // The first gives each new row at once, the second what it has
            // when its memory is full.
            if let logical = source["LogicalOp"], ["Flow Distinct", "Partial Aggregate"].contains(logical) { return above }
            return source["PhysicalOp"] == "Hash Match" || !source.has("GroupBy") ? all : above
        case .keep, .temporaryIndexSeek: return source["LogicalOp"] == "Eager Spool" ? all : above
        case .window, .gather: return above
        // A limit of its own can be zero, a number in the statement is not.
        case .limit:
            let limit = source.sections.first { $0.name == "TopExpression" }?.values.first
            return Demand(start: limit?.wholeMatch(of: /\([1-9]\d*\)/) == nil ? .unknown : above.start)
        case .append where input == 0 || above.isTakenWhole: return above
        case .hashJoin where source["PhysicalOp"] == "Hash Match":
            // The table in memory is filled first. Without a row in it most
            // joins have no use for the other input.
            return input == 0 ? all : Demand(start: other(than: above), isTakenWhole: above.isTakenWhole)
        case .nestedLoop:
            if input == 0 { return above }
            let joins = ["Inner Join", "Left Outer Join", "Cross Join"].contains(source["LogicalOp"])
            return Demand(start: other(than: above), isTakenWhole: above.isTakenWhole && joins)
        // It ends with the shorter of its inputs.
        case .mergeJoin: return Demand(start: input == 0 ? above.start : other(than: above))
        case .group:
            let passes = [
                "Assert", "Bitmap", "Collapse", "Compute Scalar", "Parallelism", "Segment", "Split",
            ].contains(source["PhysicalOp"]) || source["PhysicalOp"] == "Filter" && !source.isOn("StartupExpression")
            return passes ? above : Demand()
        default: return Demand()
        }
    }

    /// The start of an input that is of use only when another has rows.
    private static func other(than above: Demand) -> Demand.Start { above.start == .unknown ? .unknown : .unlessEmpty }
}
