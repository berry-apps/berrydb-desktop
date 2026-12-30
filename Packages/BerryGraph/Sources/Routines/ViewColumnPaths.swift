import BerryDriverKit

/// The columns that a column of a view comes from, one behind the other.
public struct ViewColumnPath: Sendable, Hashable {
    /// The first is what the view reads itself, and the last is the farthest
    /// that is known.
    public let steps: [ViewColumnStep]
    /// Why nothing is known behind the last one, which is of a view or may be.
    /// Nil where the path ends there.
    public let gap: RoutineGap?

    public init(steps: [ViewColumnStep], gap: RoutineGap? = nil) {
        self.steps = steps
        self.gap = gap
    }
}

/// What is known of a view and of those that its columns come from, which are
/// asked one after another. Each answer makes the paths longer, so what is
/// known can be shown before the last one has come.
public struct ViewColumnPaths: Sendable {
    /// Views on views end somewhere, and a path of more steps says nothing at
    /// a glance.
    static let mostSteps = 10
    /// Each takes a few statements.
    static let mostViews = 30

    public let view: TableRef
    /// By references without a catalog. A view that was not asked has a gap,
    /// and what has no entry is a table.
    private var known: [TableRef: ViewColumns]
    private let kinds: [TableRef: SchemaObjectKind]
    /// In the order in which they are asked, with their distance from `view`.
    private var waiting: [(view: TableRef, steps: Int)] = []
    private var asked = 1

    /// - Parameters:
    ///   - columns: what the server said about `view` itself.
    ///   - kinds: the listed tables and views. A source that is not among them
    ///     can be a view, and is taken as one that was not read.
    public init(of view: TableRef, _ columns: ViewColumns, kinds: [TableRef: SchemaObjectKind]) {
        self.view = view
        self.kinds = kinds
        known = [view: columns]
        wait(for: columns, behind: 0)
    }

    public var columns: ViewColumns { known[view] ?? ViewColumns(gap: .notGiven) }

    /// The view to ask about next. Nil when no other one is followed.
    public var next: TableRef? { asked < Self.mostViews ? waiting.first?.view : nil }

    /// Takes the answer about `next`.
    public mutating func add(_ columns: ViewColumns) {
        guard next != nil else { return }
        let (view, steps) = waiting.removeFirst()
        asked += 1
        known[view] = columns
        wait(for: columns, behind: steps)
    }

    private mutating func wait(for columns: ViewColumns, behind steps: Int) {
        // In an order that does not change from one reading to the next.
        let sources = Set(columns.sources.values.compactMap { $0?.table }).subtracting(columns.foreignTables)
            .sorted { ($0.catalog ?? "", $0.database ?? "", $0.name) < ($1.catalog ?? "", $1.database ?? "", $1.name) }
        for table in sources where known[table] == nil && kinds[table] != .table {
            known[table] = ViewColumns(gap: .notReadYet)
            if kinds[table] == .view, steps + 1 < Self.mostSteps { waiting.append((table, steps + 1)) }
        }
    }

    /// The path of a column of `view`. Nil when it comes from no single
    /// column, or that is not known, which `ViewColumns.origin(of:)` tells.
    public func path(of column: String) -> ViewColumnPath? {
        guard case .column(let first) = columns.origin(of: column) else { return nil }
        var steps = [first], seen: Set<ViewColumnStep> = [ViewColumnStep(table: view, column: column), first]
        while let last = steps.last, let source = known[last.table] {
            switch source.origin(of: last.column) {
            case .noSingleColumn: return ViewColumnPath(steps: steps)
            case .notKnown(let gap): return ViewColumnPath(steps: steps, gap: gap)
            case .column(let next):
                // Views cannot read each other in a circle, but each was read
                // at another moment.
                guard steps.count < Self.mostSteps, seen.insert(next).inserted else { return ViewColumnPath(steps: steps, gap: .notReadYet) }
                steps.append(next)
            }
        }
        return ViewColumnPath(steps: steps)
    }
}
