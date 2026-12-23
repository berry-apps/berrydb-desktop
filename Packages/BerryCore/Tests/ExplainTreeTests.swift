import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

/// EXPLAIN plan tree parsing.
@Suite("ExplainTreeParser")
struct ExplainTreeTests {
    @Test func parsesSQLiteQueryPlanByIDParent() throws {
        let columns = ["id", "parent", "notused", "detail"].map {
            ColumnMeta(name: $0, declaredType: "")
        }
        let rows: [[BerryValue]] = [
            [.int(3), .int(0), .int(0), .text("SCAN users")],
            [.int(8), .int(3), .int(0), .text("SEARCH orders USING INDEX idx (user_id=?)")],
        ]
        let tree = try #require(ExplainTreeParser.parse(columns: columns, rows: rows))
        #expect(tree.count == 1)
        #expect(tree[0].text == "SCAN users")
        #expect(tree[0].children.count == 1)
        #expect(tree[0].children[0].text.hasPrefix("SEARCH orders"))
    }

    @Test func parsesPostgresIndentedPlan() throws {
        let columns = [ColumnMeta(name: "QUERY PLAN", declaredType: "text")]
        let rows: [[BerryValue]] = [
            [.text("Nested Loop  (cost=0.29..16.34 rows=1 width=8)")],
            [.text("  ->  Seq Scan on users  (cost=0.00..1.05 rows=1 width=4)")],
            [.text("        Filter: (active IS TRUE)")],
            [.text("  ->  Index Scan using idx on orders  (cost=0.29..15.28 rows=1 width=12)")],
        ]
        let tree = try #require(ExplainTreeParser.parse(columns: columns, rows: rows))
        #expect(tree.count == 1)
        #expect(tree[0].text.hasPrefix("Nested Loop"))
        #expect(tree[0].children.count == 2)
        #expect(tree[0].children[0].text.hasPrefix("Seq Scan on users"))
        #expect(tree[0].children[0].children.first?.text == "Filter: (active IS TRUE)")
        #expect(tree[0].children[1].text.hasPrefix("Index Scan using idx"))
    }

    @Test func flatOutputFallsBackToNil() {
        // MySQL tabular EXPLAIN (multi-column) → no tree.
        let columns = ["id", "select_type", "table"].map { ColumnMeta(name: $0, declaredType: "") }
        let rows: [[BerryValue]] = [[.int(1), .text("SIMPLE"), .text("users")]]
        #expect(ExplainTreeParser.parse(columns: columns, rows: rows) == nil)
        // A single text column without arrows (a plain message) → no tree.
        let single = [ColumnMeta(name: "msg", declaredType: "text")]
        #expect(ExplainTreeParser.parse(columns: single, rows: [[.text("hello")]]) == nil)
    }

 /// Query Replay stores this string verbatim
 /// — round-trips through `JSONSerialization` back into the same
    /// id/text/children shape.
    @Test func planNodeJSONStringRoundTripsTheTree() throws {
        let tree = [PlanNode(id: 1, text: "Seq Scan on orders", children: [
            PlanNode(id: 2, text: "Filter: (active IS TRUE)"),
        ])]

        let json = try #require(PlanNode.jsonString(of: tree))
        let decoded = try #require(
            try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]]
        )

        #expect(decoded.count == 1)
        #expect(decoded[0]["text"] as? String == "Seq Scan on orders")
        let children = try #require(decoded[0]["children"] as? [[String: Any]])
        #expect(children.count == 1)
        #expect(children[0]["text"] as? String == "Filter: (active IS TRUE)")
    }

    // MARK: Plans kept with a saved run

    private func kept(_ format: PlanFormat, _ columns: [String], _ rows: [[BerryValue]]) -> [PlanNode]? {
        PlanNode.kept(from: RawPlan(
            format: format, columns: columns.map { ColumnMeta(name: $0, declaredType: "") }, rows: rows
        ))
    }

    @Test func keepsAPlanTreeAsATree() throws {
        let tree = try #require(kept(.postgresText, ["QUERY PLAN"], [
            [.text("Limit  (cost=0.00..1.05)")], [.text("  ->  Seq Scan on users  (cost=0.00..1.05)")],
        ]))
        #expect(tree.map(\.text) == ["Limit  (cost=0.00..1.05)"])
        #expect(tree.first?.children.map(\.text) == ["Seq Scan on users  (cost=0.00..1.05)"])
    }

    /// MySQL's `EXPLAIN`, whose columns are NULL where they do not apply.
    @Test func keepsATabularPlanAsOneNodePerRow() {
        let nodes = kept(.mysqlTable, ["id", "table", "key", "rows"], [
            [.int(1), .text("users"), .null, .int(7)], [.int(1), .text("orders"), .text("idx"), .int(2)],
        ])
        #expect(nodes == [
            PlanNode(id: 1, text: "id: 1, table: users, rows: 7"),
            PlanNode(id: 2, text: "id: 1, table: orders, key: idx, rows: 2"),
        ])
    }

    /// A plan of one operator has no arrow to read a tree from.
    @Test func keepsAOneNodePostgresPlan() {
        let nodes = kept(.postgresText, ["QUERY PLAN"], [
            [.text("Seq Scan on users  (cost=0.00..1.05)")], [.text("  Filter: (id = 1)\n\n  Buffers: shared hit=1")],
        ])
        #expect(nodes == [
            PlanNode(id: 1, text: "Seq Scan on users  (cost=0.00..1.05)"), PlanNode(id: 2, text: "  Filter: (id = 1)"),
            PlanNode(id: 3, text: "  Buffers: shared hit=1"),
        ])
    }

    /// The document has line breaks, and its text can hold an arrow.
    @Test func keepsShowplanXMLWhole() {
        let xml = "<ShowPlanXML>\n<Stmt StatementText=\"SELECT 1 -- a -> b\"/>\n</ShowPlanXML>"
        #expect(kept(.sqlServerShowplanXML, ["plan"], [[.text(xml)]]) == [PlanNode(id: 1, text: xml)])
    }

    @Test func keepsNothingOfAnEmptyAnswer() {
        #expect(kept(.mysqlTable, ["id", "table"], []) == nil)
        #expect(kept(.postgresText, ["QUERY PLAN"], [[.text("\n")], [.null]]) == nil)
        #expect(kept(.sqlServerShowplanXML, ["plan"], [[.null]]) == nil)
    }

    @Test func planNodeJSONStringOfEmptyTreeIsAnEmptyArray() {
        #expect(PlanNode.jsonString(of: []) == "[]")
    }
}
