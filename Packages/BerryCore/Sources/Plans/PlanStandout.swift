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
        /// No step has as large a part as compiling the statement, whose
        /// milliseconds the server counts in the steps.
        case compiling(time: Double)
        /// A step was used although it is turned off, so its cost says
        /// nothing.
        case stepTurnedOff
        case severalStatements
        case noNumbers
    }

    public var finding: Finding
    /// Whether the numbers were measured. Without a clock a measured plan
    /// has a cost all the same.
    public var basis: PlanWeights.Basis
    /// The cost of the plan, or the milliseconds the statement took.
    public var total: Double
    /// What the statement took besides its steps; nil when that is little.
    public var outside: Outside?
    /// Whether a step was used although it is turned off in the settings. Up
    /// to PostgreSQL 17 the cost shows it, later the step says so.
    public var usesStepTurnedOff = false

    /// Milliseconds that no step has.
    public struct Outside: Sendable, Equatable {
        public var time: Double
        /// Whether most of it went to triggers.
        public var isTriggers: Bool
    }

    /// Whether the heaviest step is worth pointing at.
    public var marksHeaviest: Bool {
        switch finding {
        case .heaviest, .spread: true
        case .onlyStep, .small, .compiling, .stepTurnedOff, .severalStatements, .noNumbers: false
        }
    }

    /// Below it PostgreSQL reads a few pages of 8 kB, each of which costs 1
    /// by its default settings.
    static let smallCost = 100.0
    static let smallTime = 10.0
    static let largeShare = 0.25
    static let largeShareOutside = 0.1

    static func make(of graph: PlanGraph) -> PlanStandout {
        guard let weights = graph.weights.weights else {
            let finding: Finding = switch graph.weights {
            case .stepTurnedOff: .stepTurnedOff
            case .severalStatements: .severalStatements
            default: .noNumbers
            }
            // The statement was measured, but not how its time is divided.
            guard let time = graph.executionTime else { return PlanStandout(finding: finding, basis: .cost, total: 0) }
            return PlanStandout(finding: finding, basis: .time, total: time)
        }
        let total = weights.basis == .time ? graph.executionTime ?? weights.total : weights.total
        let work = PlanWork(of: weights.heaviest, in: graph, isRepeated: isChargedForMore(weights.heaviest, graph, weights))
        let share = weights.shares[weights.heaviest], isApproximate = weights.isApproximate[weights.heaviest]
        let compiling = weights.basis == .time ? (graph.compileTime ?? 0) / (graph.processes.max() ?? 1) : 0
        let finding: Finding = if compiling >= max(smallTime, largeShare * total, share * weights.total - compiling) {
            .compiling(time: compiling)
        } else if graph.steps.count == 1 {
            .onlyStep(work, rows: graph.steps[0].estimate?.rows)
        } else if weights.total < (weights.basis == .time ? smallTime : graph.smallCost) {
            .small
        } else if share >= largeShare {
            .heaviest(work, share: share, isApproximate: isApproximate)
        } else {
            .spread(work, share: share, isApproximate: isApproximate)
        }
        return PlanStandout(
            finding: finding, basis: weights.basis, total: total, outside: outside(of: graph, weights),
            usesStepTurnedOff: graph.steps.contains(where: \.isTurnedOff)
        )
    }

    /// Whether the plan pays for more than one run of a step without saying
    /// how many there are.
    private static func isChargedForMore(_ id: Int, _ graph: PlanGraph, _ weights: PlanWeights) -> Bool {
        guard weights.basis == .cost, let estimate = graph.steps[id].estimate, estimate.runs == nil else { return false }
        return weights.shares[id] * weights.total > estimate.statedCost * 1.5
    }

    /// The shares are parts of what the steps took. A trigger that fires
    /// after them is in the time of the statement alone.
    private static func outside(of graph: PlanGraph, _ weights: PlanWeights) -> Outside? {
        guard weights.basis == .time, let whole = graph.executionTime else { return nil }
        let time = whole - weights.total
        guard time >= 1, time > whole * largeShareOutside else { return nil }
        return Outside(time: time, isTriggers: graph.triggers.reduce(0) { $0 + ($1.time ?? 0) } > time / 2)
    }
}

/// What one step does, with the names and numbers a sentence about it needs.
public enum PlanWork: Sendable, Equatable {
    /// `finding` is the number of rows that pass the condition of the read;
    /// nil without a condition.
    case readingAll(of: String, finding: Double? = nil)
    /// Some steps above can end the read early.
    case reading(String)
    case readingIndex(String, table: String)
    /// In the order of an index, and some steps above can end it early.
    case readingThrough(String, index: String)
    case searching(String, index: String)
    case searchingAgain(String, index: String, times: PlanRepeats)
    case searchingManyTimes(String, index: String)
    case readingAgain(String, times: PlanRepeats)
    /// Again and again, and the plan does not tell how often.
    case readingManyTimes(String)
    /// The rows that searches of indexes have noted.
    case fetching(String)
    case fetchingAgain(String, times: PlanRepeats)
    case fetchingManyTimes(String)
    case joining(String, String)
    /// The number of tables below the join.
    case joiningMany(Int)
    case sorting(rows: Double)
    case grouping(rows: Double)
    /// Builds an index that is dropped after the statement.
    case indexing(String)
    case writing(to: String)
    /// The step in the words of the server.
    case other(String)

    /// `isRepeated` serves for a step whose number of runs is not known.
    init(of id: Int, in graph: PlanGraph, isRepeated: Bool = false) {
        let step = graph.steps[id]
        if isRepeated, let object = step.object {
            switch (step.operation, object.index) {
            case (.notedRows, _):
                self = .fetchingManyTimes(object.name)
                return
            case (.indexSeek, .named(let index, _)):
                self = .searchingManyTimes(object.name, index: index)
                return
            default: break
            }
        }
        self = Self.read(by: step, graph.repeats[id], processes: graph.processes[id])
            ?? Self.work(with: id, in: graph) ?? .other(step.nativeName)
    }

    private static func read(by step: PlanStep, _ repeats: PlanRepeats?, processes: Double) -> PlanWork? {
        guard let object = step.object else { return nil }
        switch step.operation {
        case .fullScan:
            if let again = readAgain(object, step, repeats) { return again }
            if !step.isCountedWhole { return .reading(object.name) }
            return .readingAll(of: object.name, finding: rowsFound(by: step, processes: processes))
        case .fullIndexScan:
            guard case .named(let index, _) = object.index else { return nil }
            if let again = readAgain(object, step, repeats) { return again }
            return !step.isCountedWhole
                ? .readingThrough(object.name, index: index) : .readingIndex(index, table: object.name)
        case .indexSeek:
            guard case .named(let index, _) = object.index else { return nil }
            guard let repeats else { return .searching(object.name, index: index) }
            return .searchingAgain(object.name, index: index, times: repeats)
        case .notedRows:
            guard let repeats else { return .fetching(object.name) }
            return .fetchingAgain(object.name, times: repeats)
        case .modify:
            return step.nativeName == "LockRows" ? nil : .writing(to: object.name)
        default: return nil
        }
    }

    private static func readAgain(_ object: PlanObject, _ step: PlanStep, _ repeats: PlanRepeats?) -> PlanWork? {
        if let repeats { return .readingAgain(object.name, times: repeats) }
        return step.repetition == nil ? nil : .readingManyTimes(object.name)
    }

    private static func rowsFound(by step: PlanStep, processes: Double) -> Double? {
        guard step.value("Filter") != nil || step.value("Predicate") != nil else { return nil }
        // Either the processes share the read, or each of them finds the same
        // rows.
        let isShared = step.nativeName.hasPrefix("Parallel ")
        if let measured = step.measured { return isShared ? measured.rows : measured.rows / processes }
        return step.estimate.map { isShared ? $0.rows * processes : $0.rows }
    }

    private static func work(with id: Int, in graph: PlanGraph) -> PlanWork? {
        switch graph.steps[id].operation {
        case .nestedLoop, .hashJoin, .mergeJoin: join(id, in: graph)
        case .sort: rowsRead(by: id, in: graph).map { .sorting(rows: $0) }
        case .aggregate: rowsRead(by: id, in: graph).map { .grouping(rows: $0) }
        case .temporaryIndexSeek:
            graph.steps[(id + 1)...].first { $0.parent == id && $0.object?.kind == .table }?.object
                .map { .indexing($0.name) }
        default: nil
        }
    }

    /// Of all runs and processes together.
    private static func rowsRead(by id: Int, in graph: PlanGraph) -> Double? {
        let below = graph.steps[(id + 1)...].first { $0.parent == id && ($0.role == .child || $0.role == .outer) }
        guard let below else { return nil }
        if let measured = below.measured { return measured.rows }
        guard let estimate = below.estimate, let runs = estimate.runs else { return nil }
        return estimate.rows * runs * graph.processes[below.id]
    }

    private static func join(_ id: Int, in graph: PlanGraph) -> PlanWork? {
        var names: [PlanStepRole: Set<String>] = [:]
        var aliases: [PlanStepRole: String] = [:]
        var side = PlanStepRole.child
        // The steps of a subtree follow each other.
        for step in graph.steps[(id + 1)...].prefix(while: { $0.depth > graph.steps[id].depth }) {
            if step.parent == id { side = step.role }
            guard side == .outer || side == .inner, let object = step.object, object.kind != .index else { continue }
            names[side, default: []].insert(object.name)
            aliases[side] = object.planName
        }
        if let outer = names[.outer], let inner = names[.inner], outer.count == 1, inner.count == 1,
           let first = outer.first, let second = inner.first {
            guard first == second, let one = aliases[.outer], let other = aliases[.inner], one != other else {
                return .joining(first, second)
            }
            return .joining("\(first) (\(one))", "\(second) (\(other))")
        }
        let count = names.values.reduce(Set()) { $0.union($1) }.count
        return count > 1 ? .joiningMany(count) : nil
    }
}

/// How often a step starts over, more than once.
public struct PlanRepeats: Sendable, Equatable {
    public var times: Double
    /// Whether it can be fewer: the server counts the runs below a join as
    /// if nothing ended the join early, which a LIMIT above it does.
    public var isAtMost: Bool

    public init(times: Double, isAtMost: Bool = false) {
        self.times = times
        self.isAtMost = isAtMost
    }
}

extension PlanGraph {
    /// By step, how many processes work on it side by side. Rows and runs
    /// that the server expects are those of one process.
    var processes: [Double] {
        var processes = Array(repeating: 1.0, count: steps.count)
        for step in steps {
            guard let parent = step.parent else { continue }
            processes[step.id] = Self.processes(for: step, below: steps[parent]) ?? processes[parent]
        }
        return processes
    }

    /// Nil where they are the same as above.
    private static func processes(for step: PlanStep, below parent: PlanStep) -> Double? {
        guard parent.operation == .gather else { return nil }
        // A value is worked out before the other processes start.
        guard step.role == .child || step.role == .outer else { return 1 }
        if let runs = step.measured?.runs, let above = parent.measured?.runs {
            return above > 0 ? max(1, runs / above) : 1
        }
        guard parent.value("Single Copy") != "true", let workers = parent.value("Workers Planned").flatMap(Double.init) else { return 1 }
        // The process that collects the rows helps, the less the more it has
        // to collect (`get_parallel_divisor` in costsize.c).
        return workers + max(0, 1 - 0.3 * workers)
    }

    /// By step; nil for a step that runs once or whose runs are not known.
    /// Several processes that work side by side each count as a run of the
    /// steps they share, which is no repetition.
    public var repeats: [PlanRepeats?] {
        let processes = processes
        var canBeFewer = Array(repeating: false, count: steps.count)
        return steps.map { step in
            if let parent = step.parent {
                canBeFewer[step.id] = canBeFewer[parent] || Self.countsRowsNotTaken(step, below: steps[parent])
            }
            guard !step.nativeName.hasPrefix("Parallel ") else { return nil }
            if let measured = step.measured {
                guard measured.runs.rounded() > processes[step.id].rounded(.up) else { return nil }
                return PlanRepeats(times: measured.runs.rounded())
            }
            guard let runs = step.estimate?.runs?.rounded(), runs > 1 else { return nil }
            return PlanRepeats(times: (runs * processes[step.id]).rounded(), isAtMost: canBeFewer[step.id])
        }
    }

    /// Whether the runs of `step` are counted for more rows than are taken.
    private static func countsRowsNotTaken(_ step: PlanStep, below parent: PlanStep) -> Bool {
        guard !parent.isCountedWhole else { return false }
        return switch step.role {
        case .inner: parent.operation == .nestedLoop
        case .expression: true
        default: false
        }
    }
}

extension PlanStep {
    /// Whether the read goes on to the end, as far as its numbers tell: an
    /// estimated cost is for all of it when only an empty input elsewhere
    /// would end it.
    public var isCountedWhole: Bool { !mayStopEarly || (measured == nil && isWholeUnlessEmpty) }
}
