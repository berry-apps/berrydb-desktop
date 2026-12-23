import BerryDriverKit
import Foundation

/// Reads what `EXPLAIN (FORMAT JSON)` of PostgreSQL answers.
enum PostgresPlanReader {
    /// A longer document is shown as the server sent it.
    static let sizeLimit = 32 * 1_024 * 1_024

    static func read(_ plan: RawPlan) -> PlanReading {
        do {
            let graph = try graph(of: plan)
            return graph.steps.isEmpty ? .noSteps : .plan(graph, PlanSummary.make(ofNumbersIn: graph))
        } catch {
            return .unreadable(error)
        }
    }

    /// Without a step when the statement has no plan, such as a statement
    /// that a rule replaced by nothing.
    static func graph(of plan: RawPlan) throws(PlanReadFailure) -> PlanGraph {
        let text: String
        switch plan.rows.first?.first {
        case .json(let value), .text(let value): text = value
        default: throw .missing(plan.columns.first?.name ?? "QUERY PLAN")
        }
        guard text.utf8.count <= sizeLimit else { throw .tooLarge }
        let json: OrderedJSON
        do {
            json = try OrderedJSON(text)
        } catch {
            throw error == .tooDeep ? .tooLarge : .notWellFormed
        }
        var tree = try PostgresPlanTree(json)
        tree.markReadsThatMayStopEarly()
        let weights = tree.weigh()
        if case .weighed(let weights) = weights { tree.markRepeatedReads(weights) }
        return PlanGraph(
            kind: tree.steps.contains { $0.measured != nil } ? .actual : .estimated, steps: tree.steps,
            weights: weights, attributes: tree.attributes, executionTime: tree.executionTime
        )
    }
}

/// The steps of a document with what only PostgreSQL tells about them.
struct PostgresPlanTree {
    /// What a step is to PostgreSQL. `PlanStep` has the same in words that
    /// fit every engine.
    struct Node {
        /// `Node Type`, without the variant that `PlanStep.nativeName` adds.
        var type: String
        var children: [Int] = []
    }

    private(set) var steps: [PlanStep] = []
    private(set) var nodes: [Node] = []
    private(set) var attributes: [PlanAttribute] = []
    private(set) var executionTime: Double?

    init(_ json: OrderedJSON) throws(PlanReadFailure) {
        guard json.parts[0].kind == .array else { throw .notWellFormed }
        // One element for each statement that the rules of the tables made of
        // the one that was asked about. One without a plan is a string.
        for element in json.children(of: 0) where json.parts[element].kind == .object {
            var plan: Int?
            for member in json.children(of: element) {
                let name = json.parts[member].name ?? ""
                if name == "Plan" {
                    plan = member
                    continue
                }
                attributes.append(Self.attribute(member, of: json))
                if name == "Execution Time", let time = Double(json.text(of: member)) {
                    executionTime = (executionTime ?? 0) + time
                }
            }
            guard let plan else { throw .missing("Plan") }
            try readSteps(from: plan, of: json)
        }
        // Counted apart from the walk, so that a step in a place this reader
        // does not look at is noticed instead of missing without a word.
        guard json.parts.count(where: { $0.name == "Node Type" }) == steps.count else { throw .stepsLost }
    }

    private mutating func readSteps(from root: Int, of json: OrderedJSON) throws(PlanReadFailure) {
        var waiting: [(part: Int, parent: Int?)] = [(root, nil)]
        while let (part, parent) = waiting.popLast() {
            guard json.parts[part].kind == .object else { throw .missing("Node Type") }
            guard steps.count < PlanReader.stepLimit else { throw .tooLarge }
            var below: [Int] = []
            var attributes: [PlanAttribute] = []
            for member in json.children(of: part) {
                if json.parts[member].name == "Plans" {
                    guard json.parts[member].kind == .array else { throw .missing("Plans") }
                    below = Array(json.children(of: member))
                } else {
                    attributes.append(Self.attribute(member, of: json))
                }
            }
            let id = steps.count
            let values = PostgresStepValues(attributes)
            guard let type = values["Node Type"] else { throw .missing("Node Type") }
            steps.append(values.step(
                id: id, parent: parent, depth: parent.map { steps[$0].depth + 1 } ?? 0, type: type,
                attributes: attributes, hasStepsBelow: !below.isEmpty
            ))
            nodes.append(Node(type: type))
            if let parent { nodes[parent].children.append(id) }
            for child in below.reversed() { waiting.append((child, id)) }
        }
    }

    private static func attribute(_ part: Int, of json: OrderedJSON) -> PlanAttribute {
        let isList = json.parts[part].kind == .array
        let elements = isList ? Array(json.children(of: part)) : [part]
        let isPlain = elements.allSatisfy { json.parts[$0].kind != .array && json.parts[$0].kind != .object }
        return PlanAttribute(
            name: json.parts[part].name ?? "",
            values: isPlain ? elements.map { json.text(of: $0) } : [json.source(of: part)]
        )
    }

    mutating func updateStep(_ id: Int, _ change: (inout PlanStep) -> Void) { change(&steps[id]) }
}

/// The attributes of a step by name.
private struct PostgresStepValues {
    private var values: [String: String] = [:]

    init(_ attributes: [PlanAttribute]) {
        for attribute in attributes where attribute.values.count == 1 { values[attribute.name] = attribute.values[0] }
    }

    subscript(name: String) -> String? { values[name] }

    private func number(_ name: String) -> Double? {
        values[name].flatMap(Double.init).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }

    func step(
        id: Int, parent: Int?, depth: Int, type: String, attributes: [PlanAttribute], hasStepsBelow: Bool
    ) -> PlanStep {
        PlanStep(
            id: id, parent: parent, depth: depth, operation: operation(type, hasStepsBelow: hasStepsBelow),
            nativeName: nativeName(type), object: object(type), condition: self["Index Cond"] ?? self["TID Cond"],
            role: role, estimate: estimate, measured: measured, attributes: attributes
        )
    }

    private var estimate: PlanEstimate? {
        guard let rows = number("Plan Rows"), let cost = number("Total Cost") else { return nil }
        return PlanEstimate(rows: rows, cost: cost, startupCost: number("Startup Cost") ?? 0, runs: nil)
    }

    /// The server states the average of all runs. Up to PostgreSQL 17 its rows
    /// are rounded, so their sum is off by up to half a row for each run.
    private var measured: PlanMeasurement? {
        guard let runs = number("Actual Loops") else { return nil }
        return PlanMeasurement(
            rows: (number("Actual Rows") ?? 0) * runs, runs: runs, time: number("Actual Total Time").map { $0 * runs }
        )
    }

    private var role: PlanStepRole {
        let name = self["Subplan Name"] ?? ""
        return switch self["Parent Relationship"] {
        case "Outer": .outer
        case "Inner": .inner
        case "InitPlan":
            name.hasPrefix("CTE ") ? .sharedResult(name: String(name.dropFirst(4))) : .valueBefore(name: name)
        case "SubPlan": .expression(name: name)
        default: .child
        }
    }

    private func object(_ type: String) -> PlanObject? {
        let alias = self["Alias"]
        if type == "Bitmap Index Scan" {
            return self["Index Name"].map { PlanObject(kind: .index, name: $0, planName: $0) }
        }
        if let table = self["Relation Name"] {
            let index = self["Index Name"].map { PlanIndex.named($0, coversTheRead: type == "Index Only Scan") }
            return PlanObject(
                kind: .table, schema: self["Schema"], name: table, planName: alias ?? table, index: index
            )
        }
        let name = self["CTE Name"] ?? self["Function Name"] ?? self["Table Function Name"] ?? self["Tuplestore Name"]
            ?? (type == "Subquery Scan" || type == "Function Scan" ? alias : nil)
        return name.map { PlanObject(kind: .derived, name: $0, planName: alias ?? $0) }
    }

    private func operation(_ type: String, hasStepsBelow: Bool) -> PlanOperation {
        switch type {
        case "Seq Scan", "Sample Scan", "CTE Scan", "WorkTable Scan", "Named Tuplestore Scan", "Function Scan",
            "Table Function Scan":
            .fullScan
        // Without a condition the index only gives the order.
        case "Index Scan", "Index Only Scan", "Bitmap Index Scan":
            self["Index Cond"] == nil ? .fullIndexScan : .indexSeek
        case "Tid Scan", "Tid Range Scan": .indexSeek
        case "Bitmap Heap Scan": .notedRows
        case "Foreign Scan", "Custom Scan": .remote
        case "Values Scan": .constant
        case "Result": hasStepsBelow ? .group : .constant
        case "BitmapAnd", "BitmapOr", "ProjectSet": .group
        case "Subquery Scan": .subquery
        case "Nested Loop": .nestedLoop
        case "Hash Join": .hashJoin
        case "Merge Join": .mergeJoin
        case "Hash": .hash
        case "Sort", "Incremental Sort": .sort
        case "Aggregate", "Group", "Unique", "SetOp": .aggregate
        case "WindowAgg": .window
        case "Limit": .limit
        case "Materialize", "Memoize": .keep
        case "Append", "Merge Append", "Recursive Union": .append
        case "Gather", "Gather Merge": .gather
        case "ModifyTable", "LockRows": .modify
        default: .unknown
        }
    }

    /// The name the text format gives the step. JSON has its parts apart,
    /// and people know a `HashAggregate` better than an `Aggregate` whose
    /// strategy is `Hashed`.
    private func nativeName(_ type: String) -> String {
        var name = type
        switch type {
        case "Aggregate":
            name = switch self["Strategy"] {
            case "Sorted": "GroupAggregate"
            case "Hashed": "HashAggregate"
            case "Mixed": "MixedAggregate"
            default: "Aggregate"
            }
            if let mode = self["Partial Mode"], mode != "Simple" { name = "\(mode) \(name)" }
        case "SetOp":
            name = (self["Strategy"] == "Hashed" ? "HashSetOp" : "SetOp") + (self["Command"].map { " \($0)" } ?? "")
        case "Nested Loop", "Hash Join", "Merge Join":
            if let join = self["Join Type"], join != "Inner" {
                name = "\(type.hasSuffix(" Join") ? String(type.dropLast(5)) : type) \(join) Join"
            }
        case "Index Scan", "Index Only Scan":
            if self["Scan Direction"] == "Backward" { name += " Backward" }
        case "ModifyTable": name = self["Operation"] ?? type
        case "Foreign Scan":
            if let operation = self["Operation"], operation != "Select" { name = "Foreign \(operation)" }
        case "Custom Scan":
            if let provider = self["Custom Plan Provider"] { name += " (\(provider))" }
        default: break
        }
        if self["Parallel Aware"] == "true" { name = "Parallel \(name)" }
        return self["Async Capable"] == "true" ? "Async \(name)" : name
    }
}

extension PostgresPlanTree {
    /// Marks the reads of a subquery that must run several times for its part
    /// of the cost, where the plan does not tell how often.
    mutating func markRepeatedReads(_ weights: PlanWeights) {
        guard weights.basis == .cost else { return }
        for id in steps.indices {
            guard let estimate = steps[id].estimate, estimate.runs == nil, steps[id].measured == nil,
                  steps[id].object != nil, nodes[id].children.isEmpty,
                  weights.shares[id] * weights.total > 1.5 * estimate.cost else { continue }
            updateStep(id) { $0.repetition = .manyTimes }
        }
    }

    /// Marks the reads that a step above can end before they are through.
    mutating func markReadsThatMayStopEarly() {
        let hasLimit = nodes.contains { $0.type == "Limit" }
        // Parents come first, so the answer for a parent is known.
        var mayStop = Array(repeating: false, count: steps.count)
        for id in steps.indices {
            if let parent = steps[id].parent {
                mayStop[id] = mayEnd(id, below: parent, parentMayStop: mayStop[parent], hasLimit: hasLimit)
            }
            // A sample is a part of the table by its nature.
            let isSample = nodes[id].type == "Sample Scan"
            if mayStop[id] || isSample { updateStep(id) { $0.mayStopEarly = true } }
        }
    }

    private func mayEnd(_ id: Int, below parent: Int, parentMayStop: Bool, hasLimit: Bool) -> Bool {
        switch steps[id].role {
        // Read as far as the steps that name it want.
        case .sharedResult: return hasLimit
        // One row is asked for, or a look whether there is any.
        case .valueBefore, .expression: return !isHashed(id, in: parent)
        case .child, .outer, .inner: break
        }
        switch nodes[parent].type {
        case "Limit": return true
        // These take everything from below before they give the first row.
        case "Sort", "Hash", "ModifyTable": return false
        case "Aggregate": return steps[parent].nativeName.hasSuffix("GroupAggregate") && parentMayStop
        case "Merge Join": return true
        case "Nested Loop":
            let endsAtFirstMatch = value("Inner Unique", of: parent) == "true"
                || ["Semi", "Anti"].contains(value("Join Type", of: parent) ?? "")
            return parentMayStop || steps[id].role == .inner && endsAtFirstMatch
        default: return parentMayStop
        }
    }

    func value(_ name: String, of id: Int) -> String? {
        steps[id].attributes.first { $0.name == name }?.values.first
    }

    /// Whether the rows of the subquery `id` are read once into a table in
    /// memory, instead of again for every row of `parent`.
    func isHashed(_ id: Int, in parent: Int) -> Bool {
        guard case .expression(let name) = steps[id].role else { return false }
        return steps[parent].attributes.contains { $0.values.contains { $0.names("hashed " + Self.shortName(name)) } }
    }

    /// `SubPlan 1 (returns $1)` is called `SubPlan 1` where it is used.
    static func shortName(_ name: String) -> String {
        name.range(of: " (returns ").map { String(name[..<$0.lowerBound]) } ?? name
    }
}

extension String {
    /// Whether `name` occurs, and not only as the start of a longer one.
    func names(_ name: String) -> Bool {
        var rest = self[...]
        while let range = rest.range(of: name) {
            guard let next = rest[range.upperBound...].first, next.isLetter || next.isNumber || next == "_" else {
                return true
            }
            rest = rest[range.upperBound...]
        }
        return false
    }
}
