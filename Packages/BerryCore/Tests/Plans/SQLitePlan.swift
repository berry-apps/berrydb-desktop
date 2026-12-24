import BerryDriverKit

@testable import BerryCore

/// Answers of `EXPLAIN QUERY PLAN`, written as the command line tool prints
/// them: two spaces for every level.
enum SQLitePlan {
    static let columns = ["id", "parent", "notused", "detail"].map { ColumnMeta(name: $0, declaredType: "") }

    static func raw(_ lines: String) -> RawPlan {
        var rows: [[BerryValue]] = []
        var open: [(depth: Int, id: Int64)] = []
        for (index, line) in lines.split(separator: "\n").enumerated() {
            let depth = line.prefix { $0 == " " }.count / 2
            while let last = open.last, last.depth >= depth { open.removeLast() }
            // SQLite numbers its steps by instruction, neither from 1 nor
            // without gaps.
            let id = Int64(index * 7 + 3)
            rows.append([.int(id), .int(open.last?.id ?? 0), .int(0), .text(String(line.dropFirst(depth * 2)))])
            open.append((depth, id))
        }
        return RawPlan(format: .sqliteQueryPlan, columns: columns, rows: rows)
    }

    /// The tables of the sample database and some with difficult names.
    static let objects: [SchemaObject] = [
        "customers", "orders", "order_items", "products", "employees", "order", "order items", "fts",
    ].map { SchemaObject(kind: .table, name: $0) } + [SchemaObject(kind: .view, name: "open_orders")]

    static let tables: [String: PlanSchema.Table] = [
        "customers": .init(columns: ["id", "name", "city"], indexedFirst: ["id", "name"]),
        "orders": .init(columns: ["id", "customer_id", "status", "total"], indexedFirst: ["id"]),
        "products": .init(columns: ["id", "x"], indexedFirst: ["id"]),
        "employees": .init(columns: ["id", "manager_id"], indexedFirst: ["id"]),
    ]

    static func read(
        _ lines: String, of statement: String, objects: [SchemaObject] = objects, views: [String: String] = [:],
        driver: DriverID = .sqlite
    ) -> PlanReading? {
        PlanReader.read(
            raw(lines), statement: statement, objects: objects,
            schema: PlanSchema(viewDefinitions: views, tables: tables), driver: driver
        )
    }

    static func summary(
        _ lines: String, of statement: String, objects: [SchemaObject] = objects, views: [String: String] = [:]
    ) -> PlanSummary? {
        guard case .plan(_, let summary) = read(lines, of: statement, objects: objects, views: views) else { return nil }
        return summary
    }

    static func steps(_ lines: String, of statement: String, views: [String: String] = [:]) -> [PlanStep] {
        guard case .plan(let graph, _) = read(lines, of: statement, views: views) else { return [] }
        return graph.steps
    }
}
