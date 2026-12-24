import BerryDriverKit

/// Finds the reads that go through a whole table or index, which needs the
/// statement and the plan together.
///
/// A plan alone does not tell. `SCAN orders` stands for a read that LIMIT
/// ends after five rows, for one that DISTINCT lets jump from value to value
/// in an index, for one that INTERSECT gives up once the other side is
/// through, and for one that never starts because a condition is false from
/// the outset. So only what is in `shapes` is marked, and whatever is not
/// listed there is left as a read of unknown extent.
enum SQLitePlanProof {
    private enum Loop {
        /// `SCAN t` or `SCAN t USING COVERING INDEX i`.
        case whole
        /// `SEARCH t USING …` with a condition.
        case search
    }

    private struct Shape: Sendable {
        /// How many tables FROM names.
        var tables: ClosedRange<Int>
        /// Whether the list of columns has a subquery that adds up or counts
        /// the rows of one table.
        var hasTotal = false
        /// The loops of the plan, the outermost first.
        var first: Loop
        var others: Set<Loop>
        /// Whether the first read is proven besides the innermost one. In a
        /// join it is not: SQLite gives up all loops as soon as it finds the
        /// table of a loop further in empty.
        var provesFirst: Bool

        func fits(_ select: PlainSelect) -> Bool {
            tables.contains(select.sources.count) && select.total.count == (hasTotal ? 1 : 0)
                && select.total.allSatisfy { $0.sources.count == 1 }
        }
    }

    /// Every shape here was compared with the counters of SQLite, and
    /// `SQLitePlanCorpusTests` does it again for the version it runs on. A
    /// new one needs statements there.
    private static let shapes = [
        // SELECT … FROM t WHERE … ORDER BY …
        Shape(tables: 1...1, first: .whole, others: [], provesFirst: true),
        // SELECT … FROM a JOIN b ON … JOIN c ON … WHERE … ORDER BY …
        Shape(tables: 2...64, first: .whole, others: [.whole, .search], provesFirst: false),
        // SELECT …, (SELECT sum(x) FROM b WHERE b.y = a.y) FROM a
        Shape(tables: 1...1, hasTotal: true, first: .whole, others: [.whole], provesFirst: true),
    ]

    static func mark(
        _ steps: inout [PlanStep], of statement: String, tables: [String: PlanSchema.Table], driver: DriverID
    ) {
        guard let select = PlainSelect(statement, driver: driver), select.isCertain(in: tables),
              let shape = shapes.first(where: { $0.fits(select) }) else { return }
        // Sorting takes all rows, so it changes nothing.
        let loops = steps.filter { !($0.operation == .sort && $0.nativeName.hasSuffix(" ORDER BY")) }
        guard let first = loops.first, first.parent == nil else { return }
        var others = Array(loops.dropFirst())
        if shape.hasTotal {
            guard others.count == 2, others[0].parent == nil, others[1].parent == others[0].id,
                  others[0].nativeName.hasPrefix("CORRELATED SCALAR SUBQUERY ") else { return }
            others.removeFirst()
        } else if others.contains(where: { $0.parent != nil }) {
            return
        }
        let kinds = others.map(loop)
        guard loop(first) == shape.first, kinds.allSatisfy({ $0.map(shape.others.contains) ?? false }) else { return }
        // Each table of the statement once, under its own name.
        let sources = select.sources + select.total.flatMap(\.sources)
        let read = ([first] + others).compactMap { $0.object?.planName.lowercased() }
        guard read.count == sources.count, Set(read) == Set(sources.map(\.planName)) else { return }

        if shape.provesFirst { steps[first.id].mayStopEarly = false }
        guard let innermost = others.last, kinds.last == .whole else { return }
        steps[innermost.id].mayStopEarly = false
        steps[innermost.id].repetition = others.count == 1 ? .forEachRow(of: first.object?.name ?? "") : .manyTimes
    }

    private static func loop(_ step: PlanStep) -> Loop? {
        guard step.object?.kind == .table, !step.nativeName.contains(" EXISTS") else { return nil }
        switch step.operation {
        case .fullScan: return .whole
        case .fullIndexScan:
            if case .named(_, coversTheRead: true) = step.object?.index { return .whole }
            return nil
        case .indexSeek: return step.condition == nil ? nil : .search
        default: return nil
        }
    }
}
