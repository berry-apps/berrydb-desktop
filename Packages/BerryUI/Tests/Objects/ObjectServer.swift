import BerryDriverKit
import Foundation

@testable import BerryUI

/// Answers what the tab of an object asks, records each question, and can
/// leave one without an answer.
final class ObjectServer: @unchecked Sendable {
    enum Question: Sendable, Hashable { case detail, keys, stats, definition, listing }

    struct Answers: Sendable {
        var detail = ObjectSamples.orders
        var keys = ObjectSamples.orderKeys
        var stats = ObjectSamples.stats
        var definition = "CREATE TABLE orders (\n  id integer\n);"
        var isListed = true
    }

    private let lock = NSLock()
    private var questions: [Question] = []
    private var answers = Answers()
    private var failures: [Question: any Error] = [:]
    private var silent: Set<Question> = []
    private var held: [CheckedContinuation<Void, Never>] = []

    var asked: [Question] { lock.withLock { questions } }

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

    private func ask(_ question: Question) async throws -> Answers {
        lock.withLock { questions.append(question) }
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

    var reader: ObjectReader {
        ObjectReader(
            detail: { _ in try await self.ask(.detail).detail },
            foreignKeys: { _ in try await self.ask(.keys).keys },
            stats: { _ in try await self.ask(.stats).stats },
            definition: { _ in try await self.ask(.definition).definition },
            isListed: { _ in try await self.ask(.listing).isListed }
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

    static let day = Date(timeIntervalSince1970: 1_767_225_600)
}
