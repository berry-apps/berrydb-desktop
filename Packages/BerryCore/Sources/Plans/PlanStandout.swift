/// What stands out in a plan whose steps have a cost or a time.
public struct PlanStandout: Sendable, Equatable {
    public enum Finding: Sendable, Equatable {
        /// The whole plan is one step, which is always all of it.
        case onlyStep(PlanWork, rows: Double?)
        /// So little that no step is worth a look.
        case small
        case heaviest(PlanWork, share: Double, isApproximate: Bool)
        /// No step has a large part. The largest one is named all the same.
        case spread(PlanWork, share: Double, isApproximate: Bool)
        /// A step was used although it is turned off, so its cost says
        /// nothing.
        case stepTurnedOff
        case noNumbers
    }

    public var finding: Finding
    /// Whether the numbers were measured. Without a clock a measured plan
    /// has a cost all the same.
    public var basis: PlanWeights.Basis
    /// The cost of the plan, or the milliseconds the statement took.
    public var total: Double

    /// Whether the heaviest step is worth pointing at.
    public var marksHeaviest: Bool {
        switch finding {
        case .heaviest, .spread: true
        case .onlyStep, .small, .stepTurnedOff, .noNumbers: false
        }
    }

    /// Below it PostgreSQL reads a few pages of 8 kB, each of which costs 1
    /// by its default settings.
    static let smallCost = 100.0
    static let smallTime = 10.0
    static let largeShare = 0.25

    static func make(of graph: PlanGraph) -> PlanStandout {
        guard let weights = graph.weights.weights else {
            return PlanStandout(
                finding: graph.weights == .stepTurnedOff ? .stepTurnedOff : .noNumbers, basis: .cost, total: 0
            )
        }
        let total = weights.basis == .time ? graph.executionTime ?? weights.total : weights.total
        let work = PlanWork(of: weights.heaviest, in: graph)
        let share = weights.shares[weights.heaviest], isApproximate = weights.isApproximate[weights.heaviest]
        let finding: Finding = if graph.steps.count == 1 {
            .onlyStep(work, rows: graph.steps[0].estimate?.rows)
        } else if weights.total < (weights.basis == .time ? smallTime : smallCost) {
            .small
        } else if share >= largeShare {
            .heaviest(work, share: share, isApproximate: isApproximate)
        } else {
            .spread(work, share: share, isApproximate: isApproximate)
        }
        return PlanStandout(finding: finding, basis: weights.basis, total: total)
    }
}

/// What one step does, with the names and numbers a sentence about it needs.
public enum PlanWork: Sendable, Equatable {
    case readingAll(of: String)
    /// Some steps above can end the read early.
    case reading(String)
    case readingIndex(String, table: String)
    case searching(String, index: String)
    case searchingAgain(String, index: String, times: Double)
    case readingAgain(String, times: Double)
    /// Again and again, and the plan does not tell how often.
    case readingManyTimes(String)
    /// The rows that searches of indexes have noted.
    case fetching(String)
    case joining(String, String)
    /// The number of tables below the join.
    case joiningMany(Int)
    case sorting(rows: Double)
    case grouping(rows: Double)
    case writing(to: String)
    /// The step in the words of the server.
    case other(String)

    init(of id: Int, in graph: PlanGraph) {
        let step = graph.steps[id]
        self = Self.read(by: step) ?? Self.work(with: id, in: graph) ?? .other(step.nativeName)
    }

    private static func read(by step: PlanStep) -> PlanWork? {
        guard let object = step.object else { return nil }
        let times = step.timesStarted ?? 1
        switch step.operation {
        case .fullScan:
            if times > 1 { return .readingAgain(object.name, times: times) }
            if step.repetition != nil { return .readingManyTimes(object.name) }
            return step.mayStopEarly ? .reading(object.name) : .readingAll(of: object.name)
        case .fullIndexScan:
            guard case .named(let index, _) = object.index, times <= 1, !step.mayStopEarly else { return nil }
            return .readingIndex(index, table: object.name)
        case .indexSeek:
            guard case .named(let index, _) = object.index else { return nil }
            return times > 1
                ? .searchingAgain(object.name, index: index, times: times) : .searching(object.name, index: index)
        case .notedRows: return .fetching(object.name)
        case .modify:
            return step.nativeName == "LockRows" ? nil : .writing(to: object.name)
        default: return nil
        }
    }

    private static func work(with id: Int, in graph: PlanGraph) -> PlanWork? {
        switch graph.steps[id].operation {
        case .nestedLoop, .hashJoin, .mergeJoin: join(id, in: graph)
        case .sort: rowsRead(by: id, in: graph).map { .sorting(rows: $0) }
        case .aggregate: rowsRead(by: id, in: graph).map { .grouping(rows: $0) }
        default: nil
        }
    }

    /// Of all runs together.
    private static func rowsRead(by id: Int, in graph: PlanGraph) -> Double? {
        let below = graph.steps[(id + 1)...].first { $0.parent == id && ($0.role == .child || $0.role == .outer) }
        guard let below else { return nil }
        if let measured = below.measured { return measured.rows }
        return below.estimate.flatMap { estimate in estimate.runs.map { estimate.rows * $0 } }
    }

    private static func join(_ id: Int, in graph: PlanGraph) -> PlanWork? {
        var names: [PlanStepRole: Set<String>] = [:]
        var side = PlanStepRole.child
        // The steps of a subtree follow each other.
        for step in graph.steps[(id + 1)...].prefix(while: { $0.depth > graph.steps[id].depth }) {
            if step.parent == id { side = step.role }
            guard side == .outer || side == .inner, let object = step.object, object.kind != .index else { continue }
            names[side, default: []].insert(object.name)
        }
        if let outer = names[.outer], let inner = names[.inner], outer.count == 1, inner.count == 1,
           let first = outer.first, let second = inner.first {
            return .joining(first, second)
        }
        let count = names.values.reduce(Set()) { $0.union($1) }.count
        return count > 1 ? .joiningMany(count) : nil
    }
}

extension PlanStep {
    /// How often the step begins from the start. A parallel step hands its
    /// parts out to several processes, each of which counts as a run.
    public var timesStarted: Double? {
        guard let runs = measured?.runs ?? estimate?.runs else { return nil }
        return nativeName.hasPrefix("Parallel ") ? min(runs, 1) : runs.rounded()
    }
}
