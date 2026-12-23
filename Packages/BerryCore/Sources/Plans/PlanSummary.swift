/// What a plan is said to do, in one or two sentences. Holds only what the
/// steps prove, since it is what a reader takes in first and often alone.
public enum PlanSummary: Sendable, Equatable {
    /// `columns` is empty when no permanent index can be suggested.
    case buildsTemporaryIndex(on: String, columns: [String])
    case readsEveryRow(EveryRow)
    case readsWholeIndex(WholeIndex)
    /// A search whose plan names no condition: the smallest or largest value
    /// of a column, read from an index or by going through everything.
    case searchesForExtreme(in: String)
    case unknownStep(String)
    case readsNoTable(hidesTriggers: Bool)
    case searchesEveryTable(SearchedTables)

    public struct EveryRow: Sendable, Equatable {
        /// Tables, and names that stand for a table that was not found.
        public var names: [String]
        public var unmatched: [String]
        public var mayStopEarly: Bool
        /// The other tables of the plan, when every one of them is searched
        /// by an index. Zero also when that is not certain.
        public var othersSearched: Int
    }

    public struct WholeIndex: Sendable, Equatable {
        public var index: String
        public var table: String
        /// How many other indexes are read from start to end.
        public var others: Int
        public var tableRead: TableRead
        public var mayStopEarly: Bool
    }

    /// Whether the table of an index is read besides the index.
    public enum TableRead: Sendable, Equatable {
        case none
        /// The rows the entries of the index point to.
        case throughIndex
        /// By another step.
        case elsewhere
    }

    public struct SearchedTables: Sendable, Equatable {
        /// Whether a search has a range, which can cover every row.
        public var hasRange: Bool
        public var hasVirtualTable: Bool
        /// Whether the statement can fire triggers, which no plan shows.
        public var hidesTriggers: Bool
    }

    /// `statementWrites` is whether the statement can fire triggers.
    static func make(of graph: PlanGraph, statementWrites: Bool) -> PlanSummary {
        // The result of a subquery is not a table, and the steps that build
        // it are in the plan as well.
        let reads = graph.steps.filter { step in
            switch step.operation {
            case .fullScan, .fullIndexScan, .indexSeek, .searchWithoutCondition, .temporaryIndexSeek, .filterBuild:
                step.object?.kind != .derived
            case .virtualTable, .sort, .constant, .subquery, .group, .unknown: false
            }
        }
        if let step = reads.first(where: { $0.operation == .temporaryIndexSeek }), let object = step.object {
            return .buildsTemporaryIndex(
                on: object.name, columns: object.kind == .table ? equalityColumns(step.condition) : []
            )
        }
        let unknown = graph.steps.first { $0.operation == .unknown }
        let hasVirtualTable = graph.steps.contains { $0.operation == .virtualTable }
        let whole = reads.filter { $0.operation == .fullScan || $0.operation == .filterBuild }
        if !whole.isEmpty {
            let isCertain = unknown == nil && !hasVirtualTable
            return .readsEveryRow(everyRow(of: whole, among: reads, isCertain: isCertain))
        }
        if let index = wholeIndex(among: reads) { return .readsWholeIndex(index) }
        if let object = reads.first(where: { $0.operation == .searchWithoutCondition })?.object {
            return .searchesForExtreme(in: object.name)
        }
        if let unknown { return .unknownStep(unknown.nativeName) }
        if reads.isEmpty { return .readsNoTable(hidesTriggers: statementWrites) }
        return .searchesEveryTable(SearchedTables(
            hasRange: reads.contains { isRange($0.condition) }, hasVirtualTable: hasVirtualTable,
            hidesTriggers: statementWrites
        ))
    }

    private static func everyRow(of whole: [PlanStep], among reads: [PlanStep], isCertain: Bool) -> EveryRow {
        let objects = whole.compactMap(\.object)
        let names = unique(objects.map(\.name))
        let others = Set(reads.compactMap { $0.object?.name.lowercased() }).subtracting(names.map { $0.lowercased() })
        // Two names of the plan can stand for one table when either is not
        // known, so the others can only be counted when all are.
        let canCount = isCertain && reads.allSatisfy { step in
            step.object?.kind == .table && [.fullScan, .filterBuild, .indexSeek].contains(step.operation)
        }
        return EveryRow(
            names: names, unmatched: unique(objects.filter { $0.kind == .unmatched }.map(\.name)),
            mayStopEarly: whole.contains(where: \.mayStopEarly), othersSearched: canCount ? others.count : 0
        )
    }

    private static func wholeIndex(among reads: [PlanStep]) -> WholeIndex? {
        let scans = reads.filter { $0.operation == .fullIndexScan }
        guard let object = scans.first?.object, case .named(let index, let covers) = object.index else { return nil }
        let indexes = unique(scans.compactMap { step -> String? in
            guard case .named(let name, _) = step.object?.index else { return nil }
            return name
        })
        let isReadElsewhere = reads.contains { step in
            guard step.object?.name == object.name else { return false }
            if case .named(_, coversTheRead: true) = step.object?.index { return false }
            return true
        }
        return WholeIndex(
            index: index, table: object.name, others: indexes.count - 1,
            tableRead: covers ? (isReadElsewhere ? .elsewhere : .none) : .throughIndex,
            mayStopEarly: scans.contains(where: \.mayStopEarly)
        )
    }

    /// The columns of `city=? AND country=?`; empty when the text has any
    /// other part, so that no column is suggested under a wrong name.
    private static func equalityColumns(_ condition: String?) -> [String] {
        guard let condition else { return [] }
        var columns: [String] = []
        for part in condition.split(separator: " AND ", omittingEmptySubsequences: false) {
            guard part.hasSuffix("=?"), part.count > 2 else { return [] }
            columns.append(String(part.dropLast(2)))
        }
        return columns
    }

    /// `rowid>?`, or `ANY(status)`, with which SQLite searches once for every
    /// value of a column.
    static func isRange(_ condition: String?) -> Bool {
        guard let condition else { return false }
        return condition.contains("<") || condition.contains(">") || condition.contains("ANY(")
    }

    private static func unique(_ names: [String]) -> [String] {
        var seen: Set<String> = []
        return names.filter { seen.insert($0.lowercased()).inserted }
    }
}
