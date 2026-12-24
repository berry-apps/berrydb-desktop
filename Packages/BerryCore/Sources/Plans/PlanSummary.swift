/// What a plan is said to do, in one or two sentences. Holds only what the
/// steps prove, since it is what a reader takes in first and often alone.
///
/// Most findings name the way a table is read and leave open how much of it.
/// `readsAgain`, `readsEveryRow` and `readsEveryEntry` say how much, and come
/// only from steps that `SQLitePlanProof` or `MySQLPlanReader` marked.
public struct PlanSummary: Sendable, Equatable {
    public enum Finding: Sendable, Equatable {
        case readsAgain(ReadAgain)
        /// `columns` is empty when no permanent index can be suggested.
        case buildsTemporaryIndex(on: String, columns: [String])
        case readsEveryRow(of: String)
        case readsEveryEntry(index: String, table: String)
        case readsRowByRow(RowByRow)
        case readsAlongIndex(AlongIndex)
        /// The smallest or largest value of a column, read from an index or
        /// by going through everything.
        case searchesForExtreme(in: String)
        /// A search beside others whose plan names no condition.
        case readsUnknownPart(of: String)
        case unknownStep(String)
        case readsNoTable
        /// The server found out while it planned that there is nothing left
        /// to read.
        case settledBeforehand
        case findsRows(Search)
        /// Of a plan with numbers, which tell more than the kinds of its
        /// steps.
        case standsOut(PlanStandout)
    }

    /// A whole read that starts over for each row of another one, which costs
    /// the product of both.
    public struct ReadAgain: Sendable, Equatable {
        public enum What: Sendable, Equatable {
            case table(String)
            case index(String)
        }

        public var what: What
        /// The table whose rows start it over; nil when it is more than one.
        public var forEachRowOf: String?
    }

    public struct RowByRow: Sendable, Equatable {
        /// Tables, and names that stand for a table that was not found.
        public var names: [String]
        /// Whether two of `names` can stand for one table.
        public var mayRepeatNames: Bool
        /// The other tables of the plan, when every one of them is searched
        /// by an index. Zero also when that is not certain.
        public var othersSearched: Int
        /// Indexes that other tables are read along.
        public var indexes: [String]
    }

    public struct AlongIndex: Sendable, Equatable {
        public var index: String
        public var table: String
        /// How many other indexes are read like this one.
        public var others: Int
        /// Whether the step reads the index and not its table.
        public var coversTheRead: Bool
    }

    public struct Search: Sendable, Equatable {
        /// Empty when the plan names none.
        public var names: [String]
        /// Nil for several ways at once, or when the plan does not say.
        public var index: PlanIndex?
        /// The first condition that can hold for many rows, as the server
        /// wrote it.
        public var range: String?
    }

    /// A column whose index can avoid the read of its table.
    public struct Advice: Sendable, Equatable {
        public var table: String
        public var column: String
    }

    /// An index that the server suggests, with its columns in order.
    public struct SuggestedIndex: Sendable, Equatable {
        public var table: String
        public var columns: [String]
    }

    /// What the server warns about, or what its numbers leave out.
    public enum Caution: Sendable, Equatable {
        case convertsValues
        case joinsWithoutCondition
        case leavesOutFunctions
    }

    public var finding: Finding
    /// Whether the server states how many rows it expects.
    public var hasEstimates = false
    /// How many rows the one read without an index has to its end, by the
    /// server's estimate; nil when it can start over.
    public var rowsToTheEnd: Double?
    /// The names in the plan whose table is not known.
    public var unmatched: [String] = []
    /// Names of the statement that stand for a temporary table or view, which
    /// is why `unmatched` is not empty.
    public var temporaryNamesakes: [String] = []
    /// Whether the statement can fire triggers, which no plan shows.
    public var hidesTriggers = false
    /// Whether the cost is without the work of writing the rows.
    public var leavesOutWrites = false
    public var advice: Advice?
    public var suggestedIndex: SuggestedIndex?
    public var cautions: [Caution] = []

    /// False for a plan that is cheap as a whole.
    var isWorthALook: Bool {
        if case .standsOut(let standout) = finding { standout.finding != .small } else { false }
    }

    /// Whether the heaviest step is worth pointing at.
    public var marksHeaviest: Bool {
        if case .standsOut(let standout) = finding { standout.marksHeaviest } else { false }
    }

    /// Of a plan whose steps have a cost or a time. `countsWrites` when the
    /// cost of a step that writes contains the writing.
    static func make(ofNumbersIn graph: PlanGraph, countsWrites: Bool = false) -> PlanSummary {
        // A measured plan lists the triggers it fired.
        let writes = graph.kind == .estimated
            && graph.steps.contains { $0.operation == .modify && $0.nativeName != "LockRows" }
        if graph.steps.count == 1, graph.steps[0].operation == .constant, graph.steps[0].object == nil {
            return PlanSummary(finding: .readsNoTable)
        }
        return PlanSummary(
            finding: .standsOut(PlanStandout.make(of: graph)), hidesTriggers: writes, leavesOutWrites: writes && !countsWrites
        )
    }

    static func make(
        of graph: PlanGraph, names: PlanNames, tables: [String: PlanSchema.Table], candidates: [PlainSelect.Comparison]
    ) -> PlanSummary {
        // The result of a subquery is not a table, and the steps that build
        // it are in the plan as well.
        let reads = graph.steps.filter { step in
            switch step.operation {
            case .fullScan, .fullIndexScan, .indexSeek, .searchWithoutCondition, .temporaryIndexSeek, .filterBuild:
                step.object?.kind != .derived
            default: false
            }
        }
        // `SCAN j VIRTUAL TABLE INDEX 1:` is no read of a table, so its name
        // needs no explanation.
        let unmatched = graph.steps.filter { $0.operation != .virtualTable }.compactMap(\.object)
            .filter { $0.kind == .unmatched }.map(\.name)
        let scans = reads.filter { $0.operation == .fullScan }
        return PlanSummary(
            finding: finding(of: graph, reads: reads, tables: tables, namesTables: !names.tablesNamed.isEmpty),
            hasEstimates: graph.steps.contains { $0.estimate != nil },
            rowsToTheEnd: scans.count == 1 && scans[0].estimate?.runs == 1 ? scans[0].estimate?.rows : nil,
            unmatched: unique(unmatched),
            temporaryNamesakes: unmatched.isEmpty ? [] : names.temporaryNamesakes.sorted(),
            hidesTriggers: names.writes, advice: advice(for: reads, tables, candidates)
        )
    }

    private static func finding(
        of graph: PlanGraph, reads: [PlanStep], tables: [String: PlanSchema.Table], namesTables: Bool
    ) -> Finding {
        if let again = readAgain(among: reads) { return .readsAgain(again) }
        if let step = reads.first(where: { $0.operation == .temporaryIndexSeek }), let object = step.object {
            var columns = object.kind == .table ? equalityColumns(step.condition) : []
            let indexed = tables[object.name.lowercased()]?.indexedFirst ?? []
            // SQLite had an index on it and passed it over.
            if columns.contains(where: { indexed.contains($0.lowercased()) }) { columns = [] }
            return .buildsTemporaryIndex(on: object.name, columns: columns)
        }
        let whole = reads.first { !$0.mayStopEarly && ($0.operation == .fullScan || $0.operation == .fullIndexScan) }
        if let object = whole?.object {
            if case .named(let index, coversTheRead: true) = object.index {
                return .readsEveryEntry(index: index, table: object.name)
            }
            return .readsEveryRow(of: object.name)
        }
        let unknown = graph.steps.first { $0.operation == .unknown }
        let hasVirtualTable = graph.steps.contains { $0.operation == .virtualTable }
        let scans = reads.filter { $0.operation == .fullScan || $0.operation == .filterBuild }
        if !scans.isEmpty {
            return .readsRowByRow(rowByRow(scans, among: reads, isComplete: unknown == nil && !hasVirtualTable))
        }
        if let index = alongIndex(among: reads) { return .readsAlongIndex(index) }
        if let object = reads.first(where: { $0.operation == .searchWithoutCondition })?.object {
            // In a join the value can be one of another table, which the plan
            // does not tell.
            return reads.count == 1 ? .searchesForExtreme(in: object.name) : .readsUnknownPart(of: object.name)
        }
        if let unknown { return .unknownStep(unknown.nativeName) }
        // `SELECT 1` has nothing to read in the first place.
        if reads.isEmpty, namesTables, graph.steps.contains(where: { $0.operation == .settled }),
           !graph.steps.contains(where: { $0.operation == .modify }) { return .settledBeforehand }
        return reads.isEmpty ? .readsNoTable : .findsRows(search(reads))
    }

    private static func readAgain(among reads: [PlanStep]) -> ReadAgain? {
        guard let step = reads.first(where: { $0.repetition != nil }), let object = step.object else { return nil }
        var row: String?
        if case .forEachRow(let table) = step.repetition { row = table }
        if case .named(let index, _) = object.index { return ReadAgain(what: .index(index), forEachRowOf: row) }
        return ReadAgain(what: .table(object.name), forEachRowOf: row)
    }

    private static func rowByRow(_ scans: [PlanStep], among reads: [PlanStep], isComplete: Bool) -> RowByRow {
        let objects = scans.compactMap(\.object)
        let names = unique(objects.map(\.name))
        let read = Set(names.map { $0.lowercased() })
        let others = Set(reads.compactMap { $0.object?.name.lowercased() }).subtracting(read)
        // Two names of the plan can stand for one table when either is not
        // known, so the others can only be counted when all are.
        let canCount = isComplete && reads.allSatisfy { step in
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
        return RowByRow(
            names: names, mayRepeatNames: objects.contains { $0.kind == .unmatched },
            othersSearched: canCount ? others.count : 0, indexes: unique(indexes)
        )
    }

    private static func alongIndex(among reads: [PlanStep]) -> AlongIndex? {
        let scans = reads.filter { $0.operation == .fullIndexScan }
        guard let object = scans.first?.object, case .named(let index, let covers) = object.index else { return nil }
        let indexes = unique(scans.compactMap { step -> String? in
            guard case .named(let name, _) = step.object?.index else { return nil }
            return name
        })
        return AlongIndex(index: index, table: object.name, others: indexes.count - 1, coversTheRead: covers)
    }

    private static func search(_ reads: [PlanStep]) -> Search {
        Search(
            names: unique(reads.compactMap { $0.object?.name }), index: reads.count == 1 ? reads[0].object?.index : nil,
            range: reads.lazy.compactMap(\.condition).first(where: isRange)
        )
    }

    /// Only where one table is read row by row, so that it is clear which
    /// read the index avoids.
    private static func advice(
        for reads: [PlanStep], _ tables: [String: PlanSchema.Table], _ candidates: [PlainSelect.Comparison]
    ) -> Advice? {
        let scans = reads.filter { $0.operation == .fullScan }.compactMap(\.object)
        guard scans.count == 1, let object = scans.first, object.kind == .table,
              !reads.contains(where: { $0.operation == .temporaryIndexSeek }),
              let table = tables[object.name.lowercased()] else { return nil }
        // A column without a qualifier that two tables have is an error, so
        // the one that has it is meant.
        let condition = candidates.first { condition in
            let column = condition.column
            guard (column.qualifier ?? object.planName.lowercased()) == object.planName.lowercased() else { return false }
            if condition.hasNumber, table.texts.contains(column.name) { return false }
            return table.columns.subtracting(table.notIndexable).contains(column.name)
                && !table.indexedFirst.contains(column.name)
        }
        return condition.map { Advice(table: object.name, column: $0.column.name) }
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
