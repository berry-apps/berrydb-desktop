import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

@testable import BerryUI

/// Answers what the tab of an object asks, records each question, and can
/// leave one without an answer.
final class ObjectServer: @unchecked Sendable {
    enum Question: Sendable, Hashable { case detail, keys, sources, sourcesBehind, rules, stats, definition, listing, routine }

    struct Answers: Sendable {
        var detail = ObjectSamples.orders
        var keys = ObjectSamples.orderKeys
        /// Of each view, by its name. Nil on an engine for which that is not
        /// known.
        var sources: [String: ViewColumns]?
        var listed: [TableRef: SchemaObjectKind] = [:]
        var rules: TableRules? = TableRules()
        var stats = ObjectSamples.stats
        var definition = "CREATE TABLE orders (\n  id integer\n);"
        var isListed = true
        var routines: [RoutineInfo] = []
        /// From the store, like `history`.
        var routinesUsing: StoredRoutines<TableRoutines>?
        var recorded: StoredRoutines<RecordedRoutine>?
        /// Not asked of a server.
        var history: ObjectHistory?
        /// The person has a transaction open.
        var isTransactionOpen = false
        /// The connection was labelled Production after the page was opened.
        var isProduction = false
        /// Counts that are in the store.
        var counted: [Measurements.Kept]?
        /// Why the rows are not counted as the page opens.
        var countRefusal: ObjectReader.Refusal?
        /// How many rows a count says it has passed when it ends.
        var passedRows: Int64?
        var isCountComplete = false
        /// Nothing but the person's own connection can read.
        var hasOneConnection = false
    }

    private let lock = NSLock()
    private var questions: [Question] = []
    private var inTransaction: [Question] = []
    private var answers = Answers()
    private var failures: [Question: any Error] = [:]
    private var silent: Set<Question> = []
    private var held: [CheckedContinuation<Void, Never>] = []
    private var refusals = 0
    private var views: [String] = []

    var asked: [Question] { lock.withLock { questions } }

    /// Those that were asked on the connection of the open transaction.
    var askedInTransaction: [Question] { lock.withLock { inTransaction } }

    /// The views whose sources were asked for.
    var askedViews: [String] { lock.withLock { views } }

    /// How often a count was refused.
    var refusedCounts: Int { lock.withLock { refusals } }

    var isTransactionOpen: Bool { lock.withLock { answers.isTransactionOpen } }

    var isProduction: Bool { lock.withLock { answers.isProduction } }

    func change(_ change: (inout Answers) -> Void) { lock.withLock { change(&answers) } }

    func fail(_ question: Question, with error: (any Error)?) { lock.withLock { failures[question] = error } }

    /// Gives no answer to these from now on.
    func ignore(_ questions: Set<Question>) { lock.withLock { silent = questions } }

    /// Whether a question waits for its answer.
    var isHolding: Bool { lock.withLock { !held.isEmpty } }

    /// Answers what is waiting, and everything that comes.
    func answer() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            silent = []
            defer { held = [] }
            return held
        }
        for question in waiting { question.resume() }
    }

    private func ask(_ question: Question, _ access: ObjectReader.Access) async throws -> Answers {
        try lock.withLock {
            if access == .apart, answers.hasOneConnection, answers.isTransactionOpen { throw ObjectReader.Refusal.transactionIsOpen }
            questions.append(question)
            if access == .inTransaction { inTransaction.append(question) }
        }
        await withCheckedContinuation { continuation in
            let isHeld = lock.withLock { () -> Bool in
                guard silent.contains(question) else { return false }
                held.append(continuation)
                return true
            }
            if !isHeld { continuation.resume() }
        }
        if let failure = lock.withLock({ failures[question] }) { throw failure }
        return lock.withLock { answers }
    }

    private func count(_ access: ObjectReader.Access) async throws -> TableStats {
        if let refusal = lock.withLock({ answers.countRefusal }) {
            let given = lock.withLock { () -> Answers in
                refusals += 1
                return answers
            }
            if let passed = given.passedRows { RowCounting.report?(passed, given.isCountComplete) }
            throw refusal
        }
        let given = try await ask(.stats, access)
        if let passed = given.passedRows { RowCounting.report?(passed, given.isCountComplete) }
        return given.stats
    }

    var reader: ObjectReader {
        ObjectReader(
            detail: { _, access in try await self.ask(.detail, access).detail },
            foreignKeys: { _, access in try await self.ask(.keys, access).keys },
            rules: { _, access in try await self.ask(.rules, access).rules },
            stats: { _, access in try await self.count(access) },
            definition: { _, access in try await self.ask(.definition, access).definition },
            isListed: { _, access in try await self.ask(.listing, access).isListed },
            history: { _ in self.lock.withLock { self.answers.history } },
            counted: { _ in self.lock.withLock { self.answers.counted } },
            routine: { _, access in try await self.ask(.routine, access).routines },
            routinesUsing: { _ in self.lock.withLock { self.answers.routinesUsing } },
            recorded: { _ in self.lock.withLock { self.answers.recorded } },
            sources: { view, isBehind, access in
                self.lock.withLock { self.views.append(view.name) }
                let known = try await self.ask(isBehind ? .sourcesBehind : .sources, access).sources
                return known.map { $0[view.name] ?? ViewColumns(gap: .notGiven) }
            },
            listed: { _ in self.lock.withLock { self.answers.listed } }
        )
    }
}

/// Tables for the tests and pictures of object tabs.
enum ObjectSamples {
    static func column(
        _ name: String, _ type: String, isNullable: Bool = false, defaultValue: String? = nil, isKey: Bool = false
    ) -> ColumnInfo {
        ColumnInfo(name: name, declaredType: type, isNullable: isNullable, defaultValue: defaultValue, isPrimaryKey: isKey)
    }

    static func detail(_ name: String, schema: String? = "public", _ columns: [ColumnInfo], indexes: [IndexInfo] = []) -> TableDetail {
        TableDetail(ref: TableRef(database: schema, name: name), columns: columns, indexes: indexes, foreignKeys: [])
    }

    static func key(
        _ source: String, _ columns: [String], to target: String?, _ referenced: [String]? = ["id"], schema: String = "public",
        onDelete: ForeignKeyAction? = .noAction, isEnforced: Bool? = true, isValidated: Bool? = true
    ) -> ForeignKeyConstraint {
        let pairs = columns.enumerated().map { place, column in
            ForeignKeyConstraint.Pair(column: column, referencedColumn: referenced?[place])
        }
        return ForeignKeyConstraint(
            source: TableRef(database: "public", name: source),
            target: target.map { TableRef(database: schema, name: $0) } ?? ForeignKeyConstraint.unknownTarget,
            name: "\(source)_\(columns.joined(separator: "_"))_fkey", ordinal: 0, pairs: pairs, onDelete: onDelete,
            onUpdate: .noAction, isEnforced: isEnforced, isValidated: isValidated
        )
    }

    static func object(
        _ name: String = "orders", _ kind: SchemaObjectKind = .table, schema: String? = "public", catalog: String? = nil
    ) -> SchemaObject {
        SchemaObject(kind: kind, name: name, database: schema, catalog: catalog)
    }

    static let orders = detail("orders", [
        column("id", "bigint", defaultValue: "nextval('orders_id_seq'::regclass)", isKey: true),
        column("customer_id", "bigint"),
        column("status", "character varying(20)", defaultValue: "'open'::character varying"),
        column("total", "numeric(12,2)", isNullable: true),
        column("placed_at", "timestamp with time zone", defaultValue: "now()"),
    ], indexes: [
        IndexInfo(name: "orders_pkey", isUnique: true, columns: ["id"]),
        IndexInfo(name: "orders_customer_id_placed_at_idx", isUnique: false, columns: ["customer_id", "placed_at"]),
    ])

    static let orderKeys = [
        key("orders", ["customer_id"], to: "customers", onDelete: .cascade),
        key("order_items", ["order_id"], to: "orders"),
        key("refunds", ["order_id"], to: "orders", onDelete: .setNull, isValidated: false),
    ]

    static let stats = TableStats(
        estimatedRowCount: 1_284_000, sizeBytes: 268_435_456, engine: "heap", comment: "One row for each order of the shop."
    )

    /// The same rows from an engine that counts them.
    static let counted = TableStats(
        estimatedRowCount: 1_284_000, sizeBytes: 268_435_456, engine: nil, comment: nil,
        rowEvidence: Evidence(count: .exact, source: .query, rowsRead: 1_284_000)
    )

    /// Read 25 days before `now` and then: the rows have doubled, and nothing
    /// has scanned the second index.
    static func history(until now: Date = Date()) -> ObjectHistory {
        let start = now.addingTimeInterval(-25 * 86_400)
        let use = IndexUse(scans: 0, countsSince: start.addingTimeInterval(-3 * 86_400), watchedSince: start, watchedUntil: now)
        return .recorded(TableHistory(days: [
            SchemaStatsDay(day: 1, readAt: start, rows: 642_000, sizeBytes: 134_217_728),
            SchemaStatsDay(day: 2, readAt: now, rows: 1_284_000, sizeBytes: 268_435_456),
        ], indexes: ["orders_pkey": IndexUse(scans: 0), "orders_customer_id_placed_at_idx": use]))
    }

    /// Of the view `daily_revenue`: one column through another view, and one
    /// that comes from no single column.
    static let sources = [
        "daily_revenue": ViewColumns(placed: [
            ("day", .column(ViewColumnStep(table: table("open_orders"), column: "placed_at"))), ("total", .noSingleColumn),
        ]),
        "open_orders": ViewColumns(placed: [("placed_at", .column(ViewColumnStep(table: table("orders"), column: "placed_at")))]),
    ]

    static let listed: [TableRef: SchemaObjectKind] = [table("daily_revenue"): .view, table("open_orders"): .view, table("orders"): .table]

    static func table(_ name: String) -> TableRef { TableRef(database: "public", name: name) }

    static let day = Date(timeIntervalSince1970: 1_767_225_600)
}
