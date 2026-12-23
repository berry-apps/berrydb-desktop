/// What a plan is said to do, in one or two sentences. Holds only what the
/// steps prove, since it is what a reader takes in first and often alone.
public struct PlanSummary: Sendable, Equatable {
    public enum Finding: Sendable, Equatable {
        case readsAgain(ReadAgain)
        /// `columns` is empty when no permanent index can be suggested.
        case buildsTemporaryIndex(on: String, columns: [String])
        case readsEveryRow(EveryRow)
        case readsWholeIndex(WholeIndex)
        /// The smallest or largest value of a column, read from an index or
        /// by going through everything.
        case searchesForExtreme(in: String)
        /// A search beside others whose plan names no condition.
        case readsUnknownPart(of: String)
        case unknownStep(String)
        case readsNoTable
        case searchesEveryTable(SearchedTables)
        /// Of a plan with numbers, which tell more than the kinds of its
        /// steps.
        case standsOut(PlanStandout)
    }

    /// A full read that starts over for each row of another one, which costs
    /// the product of both.
    public struct ReadAgain: Sendable, Equatable {
        public enum What: Sendable, Equatable {
            case tables([String])
            case index(String)
        }

        public var what: What
        /// The table whose rows start it over; nil when it is more than one.
        public var forEachRowOf: String?
        public var mayStopEarly: Bool
    }

    public struct EveryRow: Sendable, Equatable {
        /// Tables, and names that stand for a table that was not found.
        public var names: [String]
        /// Whether two of `names` can stand for one table.
        public var mayRepeatNames: Bool
        public var mayStopEarly: Bool
        /// The other tables of the plan, when every one of them is searched
        /// by an index. Zero also when that is not certain.
        public var othersSearched: Int
        /// Indexes on other tables that are read from start to end.
        public var wholeIndexes: [String]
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
        /// By another step, or because the statement changes the table.
        case elsewhere
    }

    public struct SearchedTables: Sendable, Equatable {
        /// Whether a search has a range, which can cover every row.
        public var hasRange: Bool
        public var hasVirtualTable: Bool
    }

    /// Why a read may see less than everything. No plan shows it.
    public enum EarlyEnd: Sendable, Equatable {
        case limit
        /// A subquery that needs one row, or a view with a LIMIT of its own.
        case other
    }

    public enum Advice: Sendable, Equatable {
        /// An index on a column in WHERE can avoid the full read.
        case indexForCondition
        /// An index on a column of the table that is compared with others can
        /// avoid that it is read again.
        case indexForRepeatedTable(String)
    }

    public var finding: Finding
    public var earlyEnd: EarlyEnd?
    /// The names in the plan whose table is not known.
    public var unmatched: [String] = []
    /// Whether the statement can fire triggers, which no plan shows.
    public var hidesTriggers = false
    public var advice: Advice?

    /// Whether the heaviest step is worth pointing at.
    public var marksHeaviest: Bool {
        if case .standsOut(let standout) = finding { standout.marksHeaviest } else { false }
    }

    /// Of a plan whose steps have a cost or a time.
    static func make(ofNumbersIn graph: PlanGraph) -> PlanSummary {
        // A measured plan lists the triggers it fired.
        let writes = graph.kind == .estimated
            && graph.steps.contains { $0.operation == .modify && $0.nativeName != "LockRows" }
        if graph.steps.count == 1, graph.steps[0].operation == .constant, graph.steps[0].object == nil {
            return PlanSummary(finding: .readsNoTable)
        }
        return PlanSummary(finding: .standsOut(PlanStandout.make(of: graph)), hidesTriggers: writes)
    }

    static func make(of graph: PlanGraph, names: PlanNames) -> PlanSummary {
        // The result of a subquery is not a table, and the steps that build
        // it are in the plan as well.
        let reads = graph.steps.filter { step in
            switch step.operation {
            case .fullScan, .fullIndexScan, .indexSeek, .searchWithoutCondition, .temporaryIndexSeek, .filterBuild:
                step.object?.kind != .derived
            default: false
            }
        }
        let finding = finding(of: graph, reads: reads, statementWrites: names.writes)
        let unmatched = graph.steps.compactMap(\.object).filter { $0.kind == .unmatched }.map(\.name)
        return PlanSummary(
            finding: finding,
            earlyEnd: mayStopEarly(finding) ? (names.limitsRows ? .limit : .other) : nil,
            unmatched: unique(unmatched), hidesTriggers: names.writes, advice: advice(for: finding, reads, names)
        )
    }

    private static func finding(of graph: PlanGraph, reads: [PlanStep], statementWrites: Bool) -> Finding {
        if let again = readAgain(among: reads) { return .readsAgain(again) }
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
        if let index = wholeIndex(among: reads, statementWrites: statementWrites) { return .readsWholeIndex(index) }
        if let object = reads.first(where: { $0.operation == .searchWithoutCondition })?.object {
            // In a join the value can be one of another table, which the plan
            // does not tell.
            return reads.count == 1 ? .searchesForExtreme(in: object.name) : .readsUnknownPart(of: object.name)
        }
        if let unknown { return .unknownStep(unknown.nativeName) }
        if reads.isEmpty { return .readsNoTable }
        return .searchesEveryTable(SearchedTables(
            hasRange: reads.contains { isRange($0.condition) }, hasVirtualTable: hasVirtualTable
        ))
    }

    private static func readAgain(among reads: [PlanStep]) -> ReadAgain? {
        let again = reads.filter { $0.repetition != nil }
        let scans = again.filter { $0.operation == .fullScan }
        guard let first = scans.first ?? again.first, let object = first.object else { return nil }
        let steps = scans.isEmpty ? [first] : scans
        var row: String?
        if case .forEachRow(let table) = first.repetition, steps.allSatisfy({ $0.repetition == first.repetition }) {
            row = table
        }
        let what: ReadAgain.What
        if scans.isEmpty {
            guard case .named(let index, _) = object.index else { return nil }
            what = .index(index)
        } else {
            what = .tables(unique(scans.compactMap { $0.object?.name }))
        }
        return ReadAgain(what: what, forEachRowOf: row, mayStopEarly: steps.contains(where: \.mayStopEarly))
    }

    private static func everyRow(of whole: [PlanStep], among reads: [PlanStep], isCertain: Bool) -> EveryRow {
        let objects = whole.compactMap(\.object)
        let names = unique(objects.map(\.name))
        let read = Set(names.map { $0.lowercased() })
        let others = Set(reads.compactMap { $0.object?.name.lowercased() }).subtracting(read)
        // Two names of the plan can stand for one table when either is not
        // known, so the others can only be counted when all are.
        let canCount = isCertain && reads.allSatisfy { step in
            switch step.operation {
            case .fullScan, .filterBuild, .indexSeek: step.object?.kind == .table
            default: false
            }
        }
        let indexes = reads.compactMap { step -> String? in
            guard step.operation == .fullIndexScan, let object = step.object, !read.contains(object.name.lowercased()),
                  case .named(let index, _) = object.index else { return nil }
            return index
        }
        return EveryRow(
            names: names, mayRepeatNames: objects.contains { $0.kind == .unmatched },
            mayStopEarly: whole.contains(where: \.mayStopEarly), othersSearched: canCount ? others.count : 0,
            wholeIndexes: unique(indexes)
        )
    }

    private static func wholeIndex(among reads: [PlanStep], statementWrites: Bool) -> WholeIndex? {
        let scans = reads.filter { $0.operation == .fullIndexScan }
        guard let object = scans.first?.object, case .named(let index, let covers) = object.index else { return nil }
        let indexes = unique(scans.compactMap { step -> String? in
            guard case .named(let name, _) = step.object?.index else { return nil }
            return name
        })
        // An UPDATE finds its rows by an index and opens the table to change
        // them, which no step says. With a name that is not matched, another
        // step can be the one that reads the table.
        let isReadElsewhere = statementWrites || reads.contains { step in
            guard let other = step.object else { return false }
            guard other.name == object.name || other.kind == .unmatched || object.kind == .unmatched else { return false }
            if case .named(_, coversTheRead: true) = other.index { return false }
            return true
        }
        return WholeIndex(
            index: index, table: object.name, others: indexes.count - 1,
            tableRead: covers ? (isReadElsewhere ? .elsewhere : .none) : .throughIndex,
            mayStopEarly: scans.contains(where: \.mayStopEarly)
        )
    }

    private static func mayStopEarly(_ finding: Finding) -> Bool {
        switch finding {
        case .readsAgain(let read): read.mayStopEarly
        case .readsEveryRow(let read): read.mayStopEarly
        case .readsWholeIndex(let read): read.mayStopEarly
        default: false
        }
    }

    private static func advice(for finding: Finding, _ reads: [PlanStep], _ names: PlanNames) -> Advice? {
        switch finding {
        case .readsAgain(let read):
            guard case .tables(let tables) = read.what, tables.count == 1 else { return nil }
            let again = reads.filter { $0.repetition != nil && $0.operation == .fullScan }.compactMap(\.object)
            let canHelp = again.allSatisfy { $0.kind == .table && names.comparesColumns(of: $0.planName) }
            return canHelp ? .indexForRepeatedTable(tables[0]) : nil
        case .readsEveryRow:
            let scans = reads.filter { $0.operation == .fullScan }.compactMap(\.object)
            let canHelp = scans.allSatisfy { $0.kind == .table && names.isOnlySourceWithCondition($0.planName) }
            return canHelp && !scans.isEmpty ? .indexForCondition : nil
        default: return nil
        }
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

    /// `rowid>?`, `(a,b)<(?,?)`, or `ANY(status)`, with which SQLite searches
    /// once for every value of a column. An index on an expression prints
    /// `<expr>=?`, which is no range.
    static func isRange(_ condition: String?) -> Bool {
        guard let condition else { return false }
        return [">?", "<?", ">(", "<(", "ANY("].contains { condition.contains($0) }
    }

    private static func unique(_ names: [String]) -> [String] {
        var seen: Set<String> = []
        return names.filter { seen.insert($0.lowercased()).inserted }
    }
}
