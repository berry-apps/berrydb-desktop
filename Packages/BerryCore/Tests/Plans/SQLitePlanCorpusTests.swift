import BerryDriverKit
import BerryDriverSQLite
import Foundation
import SQLite3
import Testing

@testable import BerryCore

/// Whether SQLite reads what a plan is said to read. SQLite counts the steps
/// of every read that does not search, `SQLITE_STMTSTATUS_FULLSCAN_STEP`:
/// one for each row but the first, each time the read starts over. A
/// sentence that says "every" has to add up to that number.
@Suite("SQLite plans against the counters of SQLite", .timeLimit(.minutes(5)))
struct SQLitePlanCorpusTests {
    /// What the tests count, so that none of them passes with nothing seen.
    private struct Tally {
        var whole = 0, forEachRow = 0, manyTimes = 0, total = 0, advice = 0
    }

    @Test(arguments: [false, true])
    func whatIsSaidToBeReadWholeIsReadWhole(isAnalyzed: Bool) async throws {
        let database = try await CorpusDatabase(isAnalyzed: isAnalyzed)
        var tally = Tally()
        for statement in SQLitePlanCorpus.statements {
            try await check(.init(sql: statement), on: database, &tally)
        }
        var generator = StatementGenerator(seed: 20_261_224)
        for _ in 0..<1_000 { try await check(generator.next(), on: database, &tally) }
        await database.close()

        print("proven reads, SQLite \(Self.version), analyzed \(isAnalyzed): \(tally)")
        #expect(tally.whole >= 60)
        #expect(tally.forEachRow >= 60)
        #expect(tally.manyTimes >= 20)
        #expect(tally.total >= 20)
        #expect(isAnalyzed || tally.advice >= 60)
    }

    /// The counters tell these apart from whole reads, and nothing strong is
    /// said of them.
    @Test(arguments: [
        ("SELECT * FROM a40 LIMIT 5", 40), ("SELECT * FROM a40 WHERE 0", 40), ("SELECT * FROM a40 WHERE 5 = 6", 40),
        ("SELECT * FROM a40 WHERE x = 5 AND x = 6", 40), ("SELECT 5 AS n FROM a40 WHERE n = 6", 40),
        ("SELECT 1 WHERE EXISTS (SELECT 1 FROM a40)", 40), ("SELECT (SELECT x FROM a40)", 40),
        ("SELECT id FROM empty0 INTERSECT SELECT id FROM a40 ORDER BY 1", 40),
        ("SELECT a.id, b.id FROM a40 a, empty0 b", 40), ("SELECT * FROM b30 a, a40 b, empty0 c", 40),
        ("SELECT max(kind) FROM big", 400),
    ])
    func readsThatEndEarlyAreSeenAndNotCalledWhole(statement: String, rows: Int) async throws {
        let database = try await CorpusDatabase(isAnalyzed: false)
        let counted = try #require(database.scanned(statement, binding: nil))
        #expect(counted < rows - 1)
        let (graph, summary) = try #require(try await database.read(statement))
        // Of an empty table every row is read.
        let proven = graph.steps.filter { isProven($0) && $0.object?.name != "empty0" }
        #expect(proven.isEmpty)
        #expect(!isStrong(summary.finding) || statement.contains(", empty0 "))
        await database.close()
    }

    // MARK: Checks

    private func isProven(_ step: PlanStep) -> Bool {
        guard step.object?.kind != .derived else { return false }
        switch step.operation {
        case .fullScan, .fullIndexScan: return !step.mayStopEarly || step.repetition != nil
        default: return false
        }
    }

    private func isStrong(_ finding: PlanSummary.Finding) -> Bool {
        switch finding {
        case .readsAgain, .readsEveryRow, .readsEveryEntry: true
        default: false
        }
    }

    private func check(_ statement: GeneratedStatement, on database: CorpusDatabase, _ tally: inout Tally) async throws {
        guard let (graph, summary) = try await database.read(statement.sql) else { return }
        let proven = graph.steps.filter(isProven)
        #expect(isStrong(summary.finding) == !proven.isEmpty, "\(statement.sql)")
        if let advice = summary.advice {
            tally.advice += 1
            if !database.isAnalyzed { checkAdvice(advice, for: statement.sql, on: database) }
        }
        guard !proven.isEmpty else { return }

        // The loops, of which the ones that search count nothing.
        let loops = graph.steps.filter { $0.object?.kind == .table }
        for value in [nil, 3] as [Int32?] {
            let counted = try #require(database.scanned(statement.sql, binding: value))
            let expected = expectedSteps(of: loops, in: statement, on: database, binding: value)
            // An empty table can end the reads around it, which are not said
            // to be whole.
            let endsEarly = loops.count > 1 && !proven.contains { $0.repetition == nil }
                && loops.contains { database.count(entriesOf: $0) == 0 }
            let isRight = expected.contains(counted) || (endsEarly && counted < expected.max() ?? 0)
            #expect(isRight, "\(Self.version) \(counted) of \(expected): \(statement.sql)")
        }
        if proven.contains(where: { $0.repetition == .manyTimes }) { tally.manyTimes += 1 }
        if proven.contains(where: { if case .forEachRow = $0.repetition { true } else { false } }) {
            if graph.steps.contains(where: { $0.operation == .group }) { tally.total += 1 } else { tally.forEachRow += 1 }
        }
        if proven.allSatisfy({ $0.repetition == nil }) { tally.whole += 1 }
    }

    /// The steps SQLite takes when every whole read goes to the end. More
    /// than one number when it is not known how many rows the first of the
    /// loops hands on.
    private func expectedSteps(
        of loops: [PlanStep], in statement: GeneratedStatement, on database: CorpusDatabase, binding: Int32?
    ) -> [Int] {
        var totals = [0], read: [String] = []
        for loop in loops {
            let name = loop.object?.planName.lowercased() ?? ""
            defer { read.append(name) }
            guard loop.operation == .fullScan || loop.operation == .fullIndexScan else { continue }
            let steps = max(database.count(entriesOf: loop) - 1, 0)
            if read.isEmpty {
                totals = totals.map { $0 + steps }
            } else if let count = statement.countOfRows(from: read) {
                let passes = database.number(count, binding: binding)
                totals = totals.map { $0 + passes * steps }
            } else {
                let passes = loops.prefix(read.count).reduce(1) { $0 * max(database.count(entriesOf: $1), 1) }
                totals = totals.flatMap { total in (0...passes).map { total + $0 * steps } }
            }
        }
        return totals
    }

    /// Without statistics SQLite takes an index whenever a condition fits
    /// it, so the index that is suggested has to end the read.
    private func checkAdvice(_ advice: PlanSummary.Advice, for statement: String, on database: CorpusDatabase) {
        database.run(#"CREATE INDEX advised ON "\#(advice.table)" ("\#(advice.column)")"#)
        defer { database.run("DROP INDEX advised") }
        #expect(database.plan(statement).contains { $0.contains(" INDEX advised (") }, "\(Self.version) \(advice): \(statement)")
    }

    private static let version = String(cString: sqlite3_libversion())
}

// MARK: - Database

/// The corpus in a file, open twice: through the driver, for what the app
/// asks a connection, and directly, for the counters.
private final class CorpusDatabase {
    let isAnalyzed: Bool
    private let path = NSTemporaryDirectory() + "berry-corpus-\(UUID().uuidString).sqlite"
    private var handle: OpaquePointer?
    private let session: Session
    private let objects: [SchemaObject]
    private var counts: [String: Int] = [:]

    init(isAnalyzed: Bool) async throws {
        self.isAnalyzed = isAnalyzed
        #expect(sqlite3_open(path, &handle) == SQLITE_OK)
        let connection = try await SQLiteDriver().connect(.sqlite(path: path))
        session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: .sqlite(path: path), connection: connection,
            capabilities: Capabilities(explain: true), dialect: SQLiteDialect(), driverDisplayName: "SQLite",
            tunnel: nil, recordHistory: false
        )
        var setup = SQLitePlanCorpus.setup
        if isAnalyzed { setup.append("ANALYZE") }
        for sql in ["BEGIN"] + setup + ["COMMIT"] {
            #expect(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK, "\(sql)")
        }
        objects = try await SchemaCatalog(session: session).objects()
    }

    func close() async {
        sqlite3_close(handle)
        await session.connection.close()
        try? FileManager.default.removeItem(atPath: path)
    }

    func run(_ sql: String) {
        #expect(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK, "\(sql)")
    }

    /// Nil when this version of SQLite does not know the statement, or gives
    /// no plan for it.
    func read(_ statement: String) async throws -> (PlanGraph, PlanSummary)? {
        let rows = planRows(statement)
        guard !rows.isEmpty else { return nil }
        let schema = await PlanReader.schema(for: statement, objects: objects, on: session)
        let raw = RawPlan(format: .sqliteQueryPlan, columns: SQLitePlan.columns, rows: rows)
        guard case .plan(let graph, let summary) = PlanReader.read(
            raw, statement: statement, objects: objects, schema: schema, driver: .sqlite
        ) else { return nil }
        return (graph, summary)
    }

    func plan(_ statement: String) -> [String] {
        planRows(statement).compactMap { if case .text(let text) = $0[3] { text } else { nil } }
    }

    private func planRows(_ statement: String) -> [[BerryValue]] {
        let sql = statement.uppercased().hasPrefix("EXPLAIN") ? statement : "EXPLAIN QUERY PLAN " + statement
        var rows: [[BerryValue]] = []
        step(sql, binding: nil) { prepared in
            rows.append((0..<3).map { .int(sqlite3_column_int64(prepared, $0)) } + [
                .text(sqlite3_column_text(prepared, 3).map { String(cString: $0) } ?? ""),
            ])
        }
        return rows
    }

    /// Runs `statement` and gives the steps of its reads that search for
    /// nothing. A statement that asks for its plan is run without the words
    /// for that.
    func scanned(_ statement: String, binding: Int32?) -> Int? {
        let explain = "EXPLAIN QUERY PLAN "
        let sql = statement.hasPrefix(explain) ? String(statement.dropFirst(explain.count)) : statement
        return step(sql, binding: binding, atEnd: {
            Int(sqlite3_stmt_status($0, SQLITE_STMTSTATUS_FULLSCAN_STEP, 0))
        })
    }

    /// The rows of a table, or the entries of the index a step reads.
    func count(entriesOf step: PlanStep) -> Int {
        guard let object = step.object else { return 0 }
        var condition = ""
        if case .named(let index, _) = object.index {
            let sql = text("SELECT sql FROM sqlite_schema WHERE name = '\(index)'")
            if let range = sql.range(of: " WHERE ") { condition = String(sql[range.lowerBound...]) }
        }
        let query = #"SELECT count(*) FROM "\#(object.name)"\#(condition)"#
        if let count = counts[query] { return count }
        let count = number(query, binding: nil)
        counts[query] = count
        return count
    }

    func number(_ sql: String, binding: Int32?) -> Int {
        var number = 0
        let done = step(sql, binding: binding) { number = Int(sqlite3_column_int64($0, 0)) }
        #expect(done != nil, "\(sql)")
        return number
    }

    private func text(_ sql: String) -> String {
        var text = ""
        step(sql, binding: nil) { text = sqlite3_column_text($0, 0).map { String(cString: $0) } ?? "" }
        return text
    }

    /// Nil when the statement could not be prepared or run. Every parameter
    /// gets the same value, NULL for nil.
    @discardableResult
    private func step(
        _ sql: String, binding: Int32?, row: (OpaquePointer?) -> Void = { _ in }, atEnd: (OpaquePointer?) -> Int = { _ in 0 }
    ) -> Int? {
        var prepared: OpaquePointer?
        defer { sqlite3_finalize(prepared) }
        guard sqlite3_prepare_v2(handle, sql, -1, &prepared, nil) == SQLITE_OK, prepared != nil else { return nil }
        if let binding {
            for index in 0..<sqlite3_bind_parameter_count(prepared) { sqlite3_bind_int(prepared, index + 1, binding) }
        }
        var result = sqlite3_step(prepared)
        while result == SQLITE_ROW {
            row(prepared)
            result = sqlite3_step(prepared)
        }
        return result == SQLITE_DONE ? atEnd(prepared) : nil
    }
}

// MARK: - Generated statements

/// A statement with what it is made of, so that the rows its loops hand on
/// can be counted by another one.
private struct GeneratedStatement {
    var sql: String
    /// The first table, then each other with the words that join it and
    /// without them.
    var sources: [(name: String, text: String, table: String)] = []
    var conditions: [(text: String, names: Set<String>)] = []

    /// Counts the rows that come out of the loops over `names`; nil when it
    /// is not known what the statement is made of.
    func countOfRows(from names: [String]) -> String? {
        let known = Set(names)
        let used = sources.filter { known.contains($0.name) }
        guard used.count == names.count, let first = used.first else { return nil }
        // A LEFT JOIN keeps its place and its condition.
        let isOrdered = sources.contains { $0.text.contains("LEFT JOIN") }
        guard !isOrdered || sources.prefix(names.count).map(\.name) == names else { return nil }
        let joined = isOrdered
            ? used.map(\.text).joined(separator: " ")
            : first.table + used.dropFirst().map { ", " + $0.table }.joined()
        let met = conditions.filter { $0.names.isSubset(of: known) }.map { "(\($0.text))" }
        return "SELECT count(*) FROM \(joined)" + (met.isEmpty ? "" : " WHERE " + met.joined(separator: " AND "))
    }
}

/// The same statements on every run.
private struct StatementGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    /// SplitMix64.
    private mutating func roll(_ count: Int) -> Int {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return Int((value ^ (value >> 31)) % UInt64(count))
    }

    private mutating func pick<Element>(_ values: [Element]) -> Element { values[roll(values.count)] }

    private static let tables = ["a40", "a40", "b30", "b30", "c20", "c20", "d25", "w15", "empty0"]
    private static let constants = ["3", "3", "-2", "1.5", "+4", "0", "'q'", "'3'", ":v", ":v", "?1"]

    mutating func next() -> GeneratedStatement {
        switch roll(10) {
        case 0..<3: single()
        case 3..<7: join()
        default: total()
        }
    }

    private mutating func single() -> GeneratedStatement {
        let table = pick(Self.tables), alias = pick([table, "q"])
        let prefix = pick(["", "", alias + "."])
        var conditions = (0..<roll(3)).map { _ in constantCondition(prefix) }
        if roll(5) == 0 {
            conditions.append(pick([
                "x = 5 OR y = 1", "NOT x = 5", "x IS NULL", "length(x) = 1", #""nope" = 3"#, "5 = 5", "n = 6", "x + 1 = 3",
                "x = 5 AND x = 6", "x = NULL", "EXISTS (SELECT 1 FROM c20)", "x IN (SELECT x FROM c20 WHERE y = 1)",
                "x = y", "y > x", "0", "FALSE", "(0)", "1 = 0", "(y = 1 AND 0)", "abs(0)", "(y = 1 OR id = 2)",
                "x BETWEEN 1 AND 3 OR 1", "x = 3 COLLATE NOCASE", "x IS NOT 5", "x LIKE '3'",
                "CASE WHEN x = 1 THEN y = 2 AND id = 3 ELSE 0 END", "NOT x BETWEEN 1 AND y = 0",
            ]))
        }
        var sql = "SELECT " + pick(["*", "x", "\(alias).x, y", "x + 1, 5 AS n", "x AS a, -y", "5 AS n, 'a'"])
            + " FROM \(table)" + (alias == table ? "" : pick([" ", " AS "]) + alias)
        if !conditions.isEmpty { sql += " WHERE " + conditions.joined(separator: " AND ") }
        sql += pick(["", "", "", " ORDER BY y", " ORDER BY x, id DESC", " ORDER BY 1", " ORDER BY id DESC"])
        switch roll(12) {
        case 0: sql += " LIMIT 3"
        case 1: sql = sql.replacingOccurrences(of: "SELECT ", with: "SELECT DISTINCT ")
        case 2: sql = "SELECT max(x) FROM \(table)"
        case 3: sql = "SELECT id FROM \(table) INTERSECT SELECT id FROM c20"
        case 4: sql = "SELECT * FROM (\(sql)) z"
        default: break
        }
        return GeneratedStatement(sql: sql)
    }

    private mutating func constantCondition(_ prefix: String) -> String {
        let column = prefix + pick(["x", "y", "y", "id", "X"]), value = pick(Self.constants)
        switch roll(8) {
        case 0: return "\(column) BETWEEN \(value) AND \(pick(Self.constants))"
        case 1: return "\(column) IN (\(value), \(pick(Self.constants)))"
        case 2: return "\(value) \(pick(["=", "<", ">="])) \(column)"
        case 3: return "\(column) IN (\(value))"
        default: return "\(column) \(pick(["=", "=", "==", "<", "<=", ">", ">=", "<>", "!="])) \(value)"
        }
    }

    private mutating func join() -> GeneratedStatement {
        var statement = GeneratedStatement(sql: "")
        let count = 2 + roll(2), usesLeft = roll(4) == 0
        for index in 0..<count {
            let table = pick(Self.tables), name = ["a", "b", "c"][index]
            guard index > 0 else {
                statement.sources.append((name, "\(table) \(name)", "\(table) \(name)"))
                continue
            }
            let other = pick(Array(["a", "b"].prefix(index)))
            let condition = "\(name).\(pick(["x", "y"])) \(pick(["<", ">", "<>", "<=", "="])) \(other).\(pick(["x", "y"]))"
            let words: String
            if usesLeft {
                words = "LEFT JOIN \(table) \(name) ON \(condition)"
            } else if roll(3) == 0 {
                words = pick(["CROSS JOIN", "JOIN", "INNER JOIN"]) + " \(table) \(name)"
            } else {
                words = pick(["CROSS JOIN", "JOIN"]) + " \(table) \(name) ON \(condition)"
                statement.conditions.append((condition, [name, other]))
            }
            statement.sources.append((name, words, "\(table) \(name)"))
        }
        var filters: [String] = []
        for _ in 0..<roll(3) {
            let name = usesLeft ? "a" : pick(Array(["a", "b", "c"].prefix(count)))
            let filter = constantCondition(name + ".")
            filters.append(filter)
            statement.conditions.append((filter, [name]))
        }
        statement.sql = "SELECT " + pick(["*", "a.x, b.y", "a.id"]) + " FROM "
            + statement.sources.map(\.text).joined(separator: " ")
            + (filters.isEmpty ? "" : " WHERE " + filters.joined(separator: " AND "))
            + pick(["", "", " ORDER BY a.y", " ORDER BY b.x, a.id"])
        switch roll(12) {
        case 0: statement = GeneratedStatement(sql: statement.sql + " LIMIT 4")
        case 1: statement = GeneratedStatement(sql: statement.sql.replacingOccurrences(of: "SELECT ", with: "SELECT DISTINCT "))
        case 2: statement = GeneratedStatement(sql: "SELECT count(*) FROM (\(statement.sql))")
        case 3 where filters.isEmpty: statement = GeneratedStatement(sql: statement.sql.split(separator: " ORDER").first! + " WHERE a.y = 1 OR b.y = 2")
        default: break
        }
        return statement
    }

    private mutating func total() -> GeneratedStatement {
        let outer = pick(Self.tables), inner = pick(["b30", "c20", "c20", "a40", "d25", "w15"])
        var conditions = [pick([
            "b.y < a.y", "a.x <> b.x", "b.y >= a.x", "b.x > a.y", "b.y = a.y", "a.x = 3", "a.x < 3", "b.x + 0 = a.x", "b.y > b.x",
        ])]
        if roll(3) == 0 { conditions.append(constantCondition("b.")) }
        let value = pick(["count(*)", "sum(b.x)", "total(y)", "avg(b.y)", "count(b.x)", "max(b.x)", "min(b.y)", "b.x", "count(*) + 1"])
        var filters: [String] = []
        if roll(3) == 0 { filters.append(constantCondition("a.")) }
        let subquery = "(SELECT \(value) FROM \(inner) b WHERE \(conditions.joined(separator: " AND ")))"
        let item = pick([subquery, subquery, subquery + " AS n", "a.y, " + subquery, "a.y = 1 AND " + subquery, "coalesce(a.x, \(subquery))"])
        let sql = "SELECT a.id, \(item) FROM \(outer) a" + (filters.isEmpty ? "" : " WHERE " + filters[0])
            + pick(["", "", "", " ORDER BY a.y", " LIMIT 2"])
        return GeneratedStatement(
            sql: sql, sources: [("a", "\(outer) a", "\(outer) a")], conditions: filters.map { ($0, ["a"]) }
        )
    }
}
