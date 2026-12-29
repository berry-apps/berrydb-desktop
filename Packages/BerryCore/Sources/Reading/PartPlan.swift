/// Whether the server finds the rows of a part without reading those before
/// them, by its plan.
///
/// The plan has to be that of a part after a mark: the first part begins where
/// the table does, so its plan shows no search.
enum PartPlan: Sendable, Equatable {
    case seeks
    /// Each part would read the table from its beginning, or sort all that is
    /// left of it.
    case readsTable
    /// Each part would read a parent from start to end, and that has more rows
    /// than the part.
    case readsParent
    /// There is no plan, or it does not say how the rows are found.
    case notShown

    /// The names that `ReadingStatements` gives the table and a parent.
    private static let table = "c", parent = "p"

    /// - Parameters:
    ///   - graphs: of `ReadingStatements.toCheck(size:after:upTo:)`, with nil
    ///     where the server gave none. The worst of them counts.
    ///   - rows: the size of the part.
    init(of graphs: [PlanGraph?], rows: Int) {
        let plans = graphs.map { PartPlan($0, rows: rows) }
        let worstFirst: [PartPlan] = [.readsParent, .readsTable, .notShown, .seeks]
        self = worstFirst.first { plans.contains($0) } ?? .notShown
    }

    init(_ graph: PlanGraph?, rows: Int) {
        var isFound = false, readsTable = false, readsParent = false
        for step in graph?.steps ?? [] {
            // Twice, since the estimates are rough and a part may be sorted.
            if let graph, Self.rowsSorted(by: step, in: graph) > 2 * Double(rows) {
                readsTable = true
            }
            // An index of its own is searched for the step above it.
            guard let object = step.object, object.kind != .derived, object.kind != .index else { continue }
            if Self.isNamed(object.planName, Self.parent) {
                guard step.operation.readsAll else { continue }
                // A hash table of a small parent costs less than a search for
                // each row.
                if Self.rowsRead(by: step) > Double(rows) { readsParent = true }
            } else if step.operation.readsAll {
                readsTable = true
            } else if Self.isNamed(object.planName, Self.table), [.indexSeek, .notedRows].contains(step.operation) {
                isFound = true
            }
        }
        // The parent first: its scan rules out the whole table in one statement
        // as well.
        self = readsParent ? .readsParent : readsTable ? .readsTable : isFound ? .seeks : .notShown
    }

    /// Of all runs together. Without end when the plan does not tell how many
    /// rows one run reads, or how often the step runs: a parent can be read
    /// once for each row of the part.
    private static func rowsRead(by step: PlanStep) -> Double {
        guard let rows = PlanFindings.rowsRead(by: step), let runs = step.estimate?.runs else { return .infinity }
        return rows * max(runs, 1)
    }

    /// How many rows of the table `step` puts in order: 0 when it does not,
    /// and without end when the plan does not tell.
    private static func rowsSorted(by step: PlanStep, in graph: PlanGraph) -> Double {
        guard step.operation == .sort else { return 0 }
        var inputs = graph.steps.filter { $0.parent == step.id }
        // SQLite lists a sort beside the steps whose rows it takes
        // (https://www.sqlite.org/eqp.html).
        if inputs.isEmpty { inputs = graph.steps.filter { $0.parent == step.parent && $0.id < step.id } }
        let reads = graph.steps.filter { $0.object.map { isNamed($0.planName, table) } == true }
        let ofTable = inputs.filter { input in reads.contains { graph.isStep($0.id, within: input.id) } }
        return ofTable.map { $0.estimate?.rows ?? .infinity }.max() ?? 0
    }

    /// PostgreSQL adds a number to the name for each partition, as in `p_1`.
    private static func isNamed(_ name: String, _ alias: String) -> Bool {
        name == alias || name.hasPrefix(alias + "_")
    }
}

extension PlanOperation {
    /// Whether the step goes through all of a table or an index, or may do so.
    fileprivate var readsAll: Bool {
        switch self {
        case .fullScan, .fullIndexScan, .searchWithoutCondition, .temporaryIndexSeek, .filterBuild: true
        default: false
        }
    }
}
