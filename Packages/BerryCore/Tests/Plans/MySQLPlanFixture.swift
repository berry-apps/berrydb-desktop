import BerryDriverKit
import Foundation

@testable import BerryCore

/// The answers of one server to the statements of `MySQLPlanWorkload`, each
/// with the rows the server went through when it ran the statement. A file
/// holds the server's version, then the answers, each behind a line with the
/// name of the statement, `Handler_read_rnd_next` and `Handler_read_next`
/// (https://dev.mysql.com/doc/refman/8.4/en/server-status-variables.html).
/// Written by `MySQLPlanServerTests` and never by hand.
struct MySQLPlanFixture: Sendable {
    struct Answer: Sendable {
        /// The document, or the rows of the table form with a tab between the
        /// columns.
        var text: String
        var readInTable: Int
        var readInIndex: Int

        init(text: String, readInTable: Int, readInIndex: Int) {
            self.text = text
            self.readInTable = readInTable
            self.readInIndex = readInIndex
        }

        /// As a server sent it.
        init(_ plan: RawPlan, readInTable: Int, readInIndex: Int) {
            let cells = plan.rows.map { $0.map { $0.displayString ?? "NULL" } }
            self.init(
                text: plan.columns.count == 1
                    ? cells.first?.first ?? ""
                    : ([plan.columns.map(\.name)] + cells).map { $0.joined(separator: "\t") }.joined(separator: "\n"),
                readInTable: readInTable, readInIndex: readInIndex
            )
        }

        var plan: RawPlan {
            if text.hasPrefix("{") {
                return RawPlan(
                    format: .mysqlJSON, columns: [ColumnMeta(name: "EXPLAIN", declaredType: "")], rows: [[.text(text)]]
                )
            }
            let lines = text.split(separator: "\n").map { $0.split(separator: "\t", omittingEmptySubsequences: false) }
            return RawPlan(
                format: .mysqlJSON, columns: lines[0].map { ColumnMeta(name: String($0), declaredType: "") },
                rows: lines.dropFirst().map { $0.map { $0 == "NULL" ? .null : .text(String($0)) } }
            )
        }
    }

    /// One server for each form of a plan.
    static let servers = ["mysql84", "mysql2610", "mariadb118"]
    static let all = Dictionary(uniqueKeysWithValues: servers.map { server in
        (server, Result { try MySQLPlanFixture(server) })
    })

    var version: String
    var answers: [String: Answer] = [:]

    init(version: String) { self.version = version }

    private static func file(_ server: String) -> URL { PostgresPlanFixture.folder.appendingPathComponent("\(server).txt") }

    init(_ server: String) throws {
        let parts = try String(contentsOf: Self.file(server), encoding: .utf8).components(separatedBy: "\n== ")
        version = parts[0]
        for part in parts.dropFirst() {
            guard let end = part.firstIndex(of: "\n") else { throw CocoaError(.fileReadCorruptFile) }
            let head = part[..<end].split(separator: " ")
            guard head.count == 4, let table = Int(head[2]), let index = Int(head[3]) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let text = part[end...].trimmingCharacters(in: .newlines)
            answers[String(head[0])] = Answer(text: text, readInTable: table, readInIndex: index)
        }
    }

    private func finding(_ statement: MySQLPlanWorkload.Statement) -> PlanSummary.Finding? {
        answers[statement.name].flatMap { MySQLPlanWorkload.finding($0.plan, of: statement.sql) }
    }

    /// The statements whose summary says more than the server did when it ran
    /// them.
    var contradictions: [String] {
        MySQLPlanWorkload.statements.compactMap { statement in
            guard let answer = answers[statement.name], let finding = finding(statement) else {
                return "\(statement.name) is not read"
            }
            let all = answer.readInTable + answer.readInIndex
            let isTrue = switch finding {
            case .readsEveryRow(let table), .readsEveryEntry(_, let table): all >= MySQLPlanWorkload.rowCounts[table] ?? .max
            case .readsAgain(let read): read.what == .table("orders") && all > 2 * 100_000
            case .settledBeforehand: all == 0
            case .findsRows: answer.readInTable < 5_000
            default: true
            }
            return isTrue ? nil : "\(statement.name): \(finding), \(answer.readInTable) \(answer.readInIndex)"
        }
    }

    /// How many summaries say that something is read whole.
    var wholeReads: Int {
        MySQLPlanWorkload.statements.count { statement in
            switch finding(statement) {
            case .readsEveryRow, .readsEveryEntry, .readsAgain: true
            default: false
            }
        }
    }

    func write(to server: String) throws {
        let parts = MySQLPlanWorkload.statements.compactMap { statement in
            answers[statement.name].map { "== \(statement.name) == \($0.readInTable) \($0.readInIndex)\n\($0.text)" }
        }
        try ([version] + parts).joined(separator: "\n").appending("\n")
            .write(to: Self.file(server), atomically: true, encoding: .utf8)
    }
}

extension MySQLPlanWorkload {
    static let objects = [
        "customers", "products", "orders", "events", "empty_table", "small_table", "articles", "stock",
    ].map { SchemaObject(kind: .table, name: $0, database: "shop") }
        + ["late_orders", "order_counts"].map { SchemaObject(kind: .view, name: $0, database: "shop") }

    /// As the servers give them.
    static let schema = PlanSchema(
        viewDefinitions: [
            "late_orders": """
                CREATE ALGORITHM=UNDEFINED DEFINER=`root`@`%` SQL SECURITY DEFINER VIEW `late_orders` AS select \
                `orders`.`id` AS `id`,`orders`.`customer_id` AS `customer_id` from `orders` where (`orders`.`status` = 'late')
                """,
            "order_counts": """
                CREATE ALGORITHM=UNDEFINED DEFINER=`root`@`%` SQL SECURITY DEFINER VIEW `order_counts` AS select \
                `orders`.`customer_id` AS `customer_id`,count(0) AS `orders` from `orders` group by `orders`.`customer_id`
                """,
        ],
        tables: [
            "customers": .init(columns: ["id", "name", "city", "invited_by"], indexedFirst: ["id"]),
            "products": .init(columns: ["id", "name", "price"], indexedFirst: ["id"]),
            "orders": .init(
                columns: ["id", "customer_id", "product_id", "status", "total", "note"], indexedFirst: ["id", "customer_id"]
            ),
            "events": .init(columns: ["id", "month", "kind"]),
            "empty_table": .init(columns: ["id", "name"]),
        ]
    )

    /// The rows in the tables.
    static let rowCounts = ["customers": 2_000, "products": 500, "orders": 100_000, "events": 24_000, "empty_table": 0]

    static func read(_ plan: RawPlan, of statement: String) -> PlanReading? {
        PlanReader.read(plan, statement: statement, objects: objects, schema: schema, driver: .mysql)
    }

    static func finding(_ plan: RawPlan, of statement: String) -> PlanSummary.Finding? {
        guard case .plan(_, let summary)? = read(plan, of: statement) else { return nil }
        return summary.finding
    }
}
