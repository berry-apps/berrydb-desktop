import AppKit
import BerryCore
import BerryDriverKit
import Observation

/// What the review of a schema change says beyond its statements: what each
/// costs, what uses the names it changes, and whether rows are in its way.
/// None of it decides what has to be confirmed or whether Commit may run.
/// Nothing is stored, and nothing is sent to the assistant.
@MainActor
@Observable
final class SchemaReviewDetails {
    /// Where it comes from, so that a test can do without a server.
    struct Sources {
        var version: @MainActor () async -> String?
        var facts: @MainActor ([TableRef], SchemaServer) async -> SchemaFacts
        var reach: @MainActor ([ChangedName]) async -> SchemaReach
        var check: @MainActor (RowRequirement, Int64?) async -> RowCheckResult
        /// Opens a query in a tab.
        var open: @MainActor (String) -> Void
        /// Nil when they are not known.
        var routines: @MainActor ([ChangedName], SchemaReach) async -> RoutineReach? = { _, _ in nil }
    }

    let statements: [PlannedStatement]
    let ddl: TransactionDialect.DDLBehavior
    let changedNames: [ChangedName]
    /// The tables that were there before, by the names they have now.
    let tables: [TableRef]
    private(set) var server: SchemaServer
    /// Empty until the server was asked for its version.
    private(set) var costs: [StatementCost?] = []
    private(set) var requirements: [[RowRequirement]]
    private(set) var facts: SchemaFacts?
    private(set) var reach: SchemaReach?
    private(set) var results: [RowRequirement: RowCheckResult] = [:]
    private(set) var isChecking = false
    private var loading: Task<Void, Never>?
    var isLoading: Bool { loading != nil }
    /// Apart from `loading`: it reads no table of the server, so neither the
    /// other notes nor Commit wait for it.
    private var readingRoutines: Task<Void, Never>?
    var isReadingRoutines: Bool { readingRoutines != nil }
    /// Whether `sources.routines` answered, also when they are not known.
    @ObservationIgnored private var didReadRoutines = false

    @ObservationIgnored private let sources: Sources
    @ObservationIgnored let driver: DriverID
    @ObservationIgnored private let dialect: any SQLDialect
    @ObservationIgnored private var checking: Task<Void, Never>?

    init(statements: [PlannedStatement], driver: DriverID, dialect: any SQLDialect, sources: Sources) {
        self.statements = statements
        self.driver = driver
        self.dialect = dialect
        self.sources = sources
        // Statements that run one by one are not undone together, which the
        // sheet says above them.
        let standsAlone = statements.contains { $0.online?.standsAlone == true }
        ddl = standsAlone ? .notApplicable : dialect.transactions.ddl
        changedNames = ChangedName.all(in: statements)
        tables = SchemaServer.tables(before: statements)
        let server = SchemaServer(driver: driver, version: nil)
        self.server = server
        requirements = server.requirements(of: statements, dialect: dialect)
    }

    var copiesTable: Bool { SchemaReviewText.copiesTable(statements) }

    /// Whether there is anything the rows could be asked.
    var canCheck: Bool { requirements.contains { !$0.isEmpty } }

    /// Reads what is known without touching a row that belongs to somebody.
    /// Called by the sheet once it is on screen, and again when it comes back
    /// to these statements. What was cut short then is read again.
    func load() async {
        if let loading, loading.isCancelled { await loading.value }
        guard !isLoading else { return }
        if facts == nil {
            let work = Task {
                await read()
                loading = nil
            }
            loading = work
            await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        }
        await loadRoutines()
    }

    private func loadRoutines() async {
        if let readingRoutines, readingRoutines.isCancelled { await readingRoutines.value }
        if readingRoutines == nil, !didReadRoutines, let reach { readRoutines(besides: reach) }
        guard let readingRoutines else { return }
        await withTaskCancellationHandler { await readingRoutines.value } onCancel: { readingRoutines.cancel() }
    }

    private func readRoutines(besides reach: SchemaReach) {
        readingRoutines = Task {
            let routines = await sources.routines(changedNames, reach)
            if !Task.isCancelled {
                self.reach?.routines = routines
                didReadRoutines = true
            }
            readingRoutines = nil
        }
    }

    private func read() async {
        if reach == nil, !changedNames.isEmpty {
            let found = await sources.reach(changedNames)
            reach = found
            readRoutines(besides: found)
        }
        guard !tables.isEmpty else { return }
        let server = SchemaServer(driver: driver, version: await sources.version())
        let read = await sources.facts(tables, server)
        guard !Task.isCancelled else { return }
        self.server = server
        // MariaDB is told from MySQL by its version.
        requirements = server.requirements(of: statements, dialect: dialect)
        costs = server.costs(of: statements, storage: read.tables.compactMapValues(\.storage))
        facts = read
    }

    /// Looks for rows that are in the way, one statement after the other. It
    /// runs only when the button is pressed.
    @discardableResult
    func check() -> Task<Void, Never>? {
        guard !isChecking, canCheck else { return nil }
        isChecking = true
        results = [:]
        let work = Task {
            for requirement in requirements.flatMap({ $0 }) where !Task.isCancelled {
                let rows = facts?.tables[requirement.tableNow]?.rows
                let result = await sources.check(requirement, rows)
                // One that was stopped found out nothing.
                if !Task.isCancelled { results[requirement] = result }
            }
            isChecking = false
            if !Task.isCancelled { NSAccessibility.announce(L("The data was checked. The results are beside the statements.")) }
        }
        checking = work
        return work
    }

    /// Ends a check nobody will read.
    func stop() { checking?.cancel() }

    /// Ends what still reads the tables and returns once it has. SQLite
    /// without a write-ahead log cannot commit while another connection reads
    /// the file (https://www.sqlite.org/lockingv3.html).
    /// - Returns: whether `load()` was cut short and has to run again.
    func endReading() async -> Bool {
        let tasks = [checking, loading].compactMap { $0 }
        let wasLoading = isLoading
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
        return wasLoading && facts == nil
    }

    func open(_ query: String) { sources.open(query + ";") }

    /// What is said beside a statement, by its position.
    func notes(at index: Int) -> [SchemaNote] {
        var notes: [SchemaNote] = []
        if costs.indices.contains(index), let cost = costs[index] {
            let table = statements[index].changes.first?.table.name ?? ""
            let others = server.otherTablesWaiting(in: statements)[index]
            notes.append(SchemaReviewText.note(of: cost, on: table, and: others, isOlderRule: server.isNewerThanRules))
        }
        for requirement in requirements[index] {
            notes.append(SchemaReviewText.note(of: requirement, result: results[requirement]))
        }
        let statement = statements[index]
        notes += SchemaReviewText.copying(in: statement)
        let cost = costs.indices.contains(index) ? costs[index] : nil
        notes += SchemaReviewText.online(statement, cost: cost, engine: server.engine)
        return notes + SchemaReviewText.oldNames(in: statement) + SchemaReviewText.losses(in: statement)
    }
}

/// One line beside a statement.
struct SchemaNote: Hashable {
    let mark: EvidenceMark
    let text: String
    /// Lists the rows the line is about.
    var query: String?
}
