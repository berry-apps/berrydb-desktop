import BerryDriverKit

/// Two plans of one engine, step beside step. Worked out from what both hold
/// already.
public struct PlanComparison: Sendable, Equatable {
    public enum Change: Sendable, Equatable {
        case same
        /// Another way to do the same, such as an index search in place of a
        /// full read of the table.
        case replaced
        case added
        case removed
        /// The row limit that running the statement added to one of them.
        case rowLimit
    }

    /// Positions in the steps of the two plans. One is nil for a step that
    /// the other plan does not have.
    public struct Row: Sendable, Equatable {
        public var before: Int?
        public var after: Int?
        public var change: Change
    }

    public enum Total: Sendable, Equatable {
        /// Milliseconds of two statements that ran.
        case time(before: Double, after: Double)
        /// In the server's own unit.
        case cost(before: Double, after: Double)
        /// A forecast and a run have no number in common.
        case estimatedAndMeasured
        /// The server gave none, or none that can be compared.
        case unknown
    }

    /// In the order of both plans.
    public var rows: [Row]
    public var total: Total
    /// Whether the two forms in which MySQL gives an estimated and a measured
    /// plan leave only the reads of tables to compare.
    public var comparesReadsOnly = false

    public var hasSameSteps: Bool { rows.allSatisfy { [.same, .rowLimit].contains($0.change) } }

    /// Whether the totals are as good as equal. Nil without totals.
    public var isWithinNoise: Bool? {
        switch total {
        // The clock itself is not more exact than this.
        case .time(let before, let after): abs(after - before) < 1 || Self.isNoise(before, after)
        case .cost(let before, let after): Self.isNoise(before, after)
        case .estimatedAndMeasured, .unknown: nil
        }
    }

    /// Two runs of one plan differ by as much.
    private static let noise = 0.15

    private static func isNoise(_ before: Double, _ after: Double) -> Bool {
        abs(after - before) < noise * max(before, after) || before == after
    }

    /// Plans with more steps than this in the part that differs are not
    /// aligned, which takes the product of both numbers.
    private static let largest = 4_000_000

    /// Nil when the plans are too large. `addedLimits` tells which of them has
    /// a row limit that its statement does not name.
    public static func make(
        before: PlanGraph, after: PlanGraph, addedLimits: (before: Bool, after: Bool) = (false, false)
    ) -> PlanComparison? {
        let forms = [before, after].map { graph in graph.steps.contains { $0.value("access_type") != nil && $0.value("operation") != nil } }
        let readsOnly = forms[0] != forms[1]
        func steps(_ graph: PlanGraph, without limit: Int?) -> [Step] {
            graph.steps.compactMap { step in
                if step.id == limit || readsOnly && step.object?.kind != .table { return nil }
                return Step(step, depth: limit.map { step.id > $0 } == true ? step.depth - 1 : step.depth, isReadOnly: readsOnly)
            }
        }
        let limits: (Int?, Int?) = addedLimits.before == addedLimits.after || readsOnly
            ? (nil, nil) : (addedLimits.before ? before.outerLimit : nil, addedLimits.after ? after.outerLimit : nil)
        guard var rows = align(steps(before, without: limits.0), steps(after, without: limits.1)) else { return nil }
        if limits != (nil, nil) { rows.insert(Row(before: limits.0, after: limits.1, change: .rowLimit), at: limits.0 ?? limits.1 ?? 0) }
        return PlanComparison(rows: rows, total: total(before, after), comparesReadsOnly: readsOnly)
    }

    private static func total(_ before: PlanGraph, _ after: PlanGraph) -> Total {
        guard before.kind == after.kind else { return .estimatedAndMeasured }
        if before.kind == .actual, let first = before.executionTime, let second = after.executionTime {
            return .time(before: first, after: second)
        }
        // Without a clock a measured plan has a cost all the same.
        if let first = before.weights.weights, let second = after.weights.weights, first.basis == .cost, second.basis == .cost {
            return .cost(before: first.total, after: second.total)
        }
        return .unknown
    }

    // MARK: Steps side by side

    /// What is compared of a step. Numbers are left out: they differ from run
    /// to run.
    private struct Step: Equatable {
        let id: Int
        let depth: Int
        let operation: PlanOperation
        let name: String
        let object: String?
        let index: PlanIndex?

        init(_ step: PlanStep, depth: Int, isReadOnly: Bool) {
            id = step.id
            self.depth = depth
            operation = step.operation
            // MySQL writes the condition into the name of the step.
            name = isReadOnly ? "" : step.value("access_type") ?? step.nativeName
            object = step.object?.name.lowercased()
            index = step.object?.index
        }

        func isSame(as other: Step) -> Bool {
            operation == other.operation && name == other.name && object == other.object && index == other.index
        }

        func canReplace(_ other: Step) -> Bool {
            if object != nil || other.object != nil { return object == other.object && operation != .modify && other.operation != .modify }
            let joins: [PlanOperation] = [.nestedLoop, .hashJoin, .mergeJoin]
            return joins.contains(operation) ? joins.contains(other.operation) : operation == other.operation && operation != .unknown
        }
    }

    private static let lone = 1.0
    /// Less than a step removed and another one added.
    private static let replacement = 1.2

    /// The cheapest way to turn one list into the other.
    private static func align(_ before: [Step], _ after: [Step]) -> [Row]? {
        func isKept(_ a: Step, _ b: Step) -> Bool { a.depth == b.depth && a.isSame(as: b) }
        let first = zip(before, after).prefix { isKept($0, $1) }.count
        let last = zip(before.dropFirst(first).reversed(), after.dropFirst(first).reversed()).prefix { isKept($0, $1) }.count
        let a = Array(before[first..<(before.count - last)]), b = Array(after[first..<(after.count - last)])
        guard a.count * b.count <= largest else { return nil }

        let width = b.count + 1
        /// The cost for the first steps of both, by `row * width + column`.
        var costs = Array(repeating: 0.0, count: (a.count + 1) * width)
        func pairCost(_ row: Int, _ column: Int) -> Double? {
            let one = a[row - 1], other = b[column - 1]
            // Of several places that fit, the one at the same level.
            let shift = 0.001 * Double(min(abs(one.depth - other.depth), 100))
            if one.isSame(as: other) { return shift }
            return other.canReplace(one) ? replacement + shift : nil
        }
        for column in 0..<width { costs[column] = Double(column) * lone }
        for row in stride(from: 1, through: a.count, by: 1) {
            costs[row * width] = Double(row) * lone
            for column in stride(from: 1, through: b.count, by: 1) {
                var best = min(costs[(row - 1) * width + column], costs[row * width + column - 1]) + lone
                if let pair = pairCost(row, column) { best = min(best, costs[(row - 1) * width + column - 1] + pair) }
                costs[row * width + column] = best
            }
        }

        var changed: [Row] = [], row = a.count, column = b.count
        while row > 0 || column > 0 {
            let cost = costs[row * width + column]
            if row > 0, column > 0, let pair = pairCost(row, column), costs[(row - 1) * width + column - 1] + pair == cost {
                let isSame = a[row - 1].isSame(as: b[column - 1])
                changed.append(Row(before: a[row - 1].id, after: b[column - 1].id, change: isSame ? .same : .replaced))
                (row, column) = (row - 1, column - 1)
            } else if column > 0, costs[row * width + column - 1] + lone == cost {
                changed.append(Row(before: nil, after: b[column - 1].id, change: .added))
                column -= 1
            } else {
                changed.append(Row(before: a[row - 1].id, after: nil, change: .removed))
                row -= 1
            }
        }
        func kept(_ one: ArraySlice<Step>, _ other: ArraySlice<Step>) -> [Row] {
            zip(one, other).map { Row(before: $0.id, after: $1.id, change: .same) }
        }
        return kept(before.prefix(first), after.prefix(first)) + changed.reversed() + kept(before.suffix(last), after.suffix(last))
    }
}

extension PlanGraph {
    /// The step that limits the rows of the whole statement, below nothing but
    /// steps with one step under them.
    fileprivate var outerLimit: Int? {
        steps.first { $0.operation == .limit }.flatMap { $0.depth == $0.id ? $0.id : nil }
    }

    /// The tables the plan reads or changes, each once.
    public var tables: [PlanObject] {
        var names: Set<String> = []
        return steps.compactMap(\.object).filter { $0.kind == .table && names.insert("\($0.schema ?? "").\($0.name)").inserted }
    }
}
