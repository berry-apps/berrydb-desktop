import BerryCore
import BerryDriverKit
import Testing

@testable import BerryGraph

/// Migration Preview Analyzer — runs the
/// existing Schema/Index Analyzer rules against an edited `TableDesign`
/// before any DDL executes.
@Suite("Migration Preview Analyzer")
struct MigrationPreviewAnalyzerTests {
    private func column(
        _ name: String, type: String = "int", pk: Bool = false, nullable: Bool = true
    ) -> ColumnDesign {
        ColumnDesign(name: name, type: type, isNullable: nullable, isPrimaryKey: pk)
    }

    /// `orders(id PK, customer_id)` with `customers(id PK)` already in the
    /// graph — a baseline with no findings on `orders` yet.
    private func baseGraph() -> SchemaGraph {
        var g = SchemaGraph()
        g.addNode(GraphNode(id: "table:.orders", kind: .table, name: "orders"))
        g.addNode(GraphNode(id: "column:.orders.id", kind: .column, name: "id",
                            attrs: ["type": "int", "nullable": "false", "primaryKey": "true"]))
        g.addEdge(GraphEdge(src: "table:.orders", dst: "column:.orders.id", kind: .hasColumn))
        g.addNode(GraphNode(id: "table:.customers", kind: .table, name: "customers"))
        g.addNode(GraphNode(id: "column:.customers.id", kind: .column, name: "id",
                            attrs: ["type": "int", "nullable": "false", "primaryKey": "true"]))
        g.addEdge(GraphEdge(src: "table:.customers", dst: "column:.customers.id", kind: .hasColumn))
        g.addNode(GraphNode(id: "column:.customers.name", kind: .column, name: "name",
                            attrs: ["type": "text", "nullable": "true", "primaryKey": "false"]))
        g.addEdge(GraphEdge(src: "table:.customers", dst: "column:.customers.name", kind: .hasColumn))
        return g
    }

    @Test func flagsHiddenForeignKeyIntroducedByTheEdit() {
        let current = baseGraph()
        let edited = TableDesign(
            name: "orders",
            columns: [column("id", pk: true, nullable: false), column("customer_id")]
        )
        let findings = MigrationPreviewAnalyzer.preview(current: current, editing: edited, dialect: .postgres)
        #expect(Set(findings.map(\.id)).contains("schema.hidden_fk.orders.customer_id"))
    }

    @Test func omitsFindingsAlreadyPresentBeforeTheEdit() {
        // "customers" already has no primary key in the baseline — editing an
        // unrelated table ("orders") must not resurface that pre-existing debt.
        var current = baseGraph()
        current.removeNode("column:.customers.id")
        let baselineIDs = Set(InsightEngine.analyze(current, dialect: .postgres).map(\.id))
        #expect(baselineIDs.contains("schema.missing_pk.customers"))

        let edited = TableDesign(name: "orders", columns: [column("id", pk: true, nullable: false)])
        let findings = MigrationPreviewAnalyzer.preview(current: current, editing: edited, dialect: .postgres)
        #expect(!findings.map(\.id).contains("schema.missing_pk.customers"))
    }

    /// Two schemas can hold a table of the same name, and an old finding about
    /// one does not hide a new one about the other.
    @Test func aFindingInAnotherSchemaIsNotTheSame() {
        func logs(in schema: String) -> TableDesign { TableDesign(name: "logs", database: schema, columns: [column("note")]) }
        let current = MigrationPreviewAnalyzer.applying(logs(in: "archive"), to: SchemaGraph())
        func added(in schema: String) -> [String] {
            MigrationPreviewAnalyzer.preview(current: current, editing: logs(in: schema), dialect: .postgres).map(\.id)
        }
        #expect(added(in: "shop") == ["schema.missing_pk.shop.logs"])
        #expect(added(in: "archive").isEmpty)
    }

    @Test func flagsMissingPrimaryKeyWhenTheEditDropsIt() {
        let current = baseGraph()
        // Dropping the PK column, keeping only a plain one.
        let edited = TableDesign(name: "orders", columns: [column("note", nullable: true)])
        let findings = MigrationPreviewAnalyzer.preview(current: current, editing: edited, dialect: .postgres)
        #expect(Set(findings.map(\.id)).contains("schema.missing_pk.orders"))
    }

    /// Before the rename `orders` has no primary key, and a column that looks
    /// like a foreign key.
    @Test func aRenameBringsBackNoOldFinding() {
        var current = baseGraph()
        current.removeNode("column:.orders.id")
        current.addNode(GraphNode(id: "column:.orders.customer_id", kind: .column, name: "customer_id",
                                  attrs: ["type": "int", "nullable": "true", "primaryKey": "false"]))
        current.addEdge(GraphEdge(src: "table:.orders", dst: "column:.orders.customer_id", kind: .hasColumn))
        current.addEdge(GraphEdge(src: "table:.orders", dst: "table:.customers", kind: .references))
        func added(_ design: TableDesign, renamedFrom old: String?) -> Set<String> {
            Set(MigrationPreviewAnalyzer.preview(current: current, editing: design, renamedFrom: old, dialect: .postgres).map(\.id))
        }
        var edited = TableDesign(name: "purchases", columns: [column("customer_id")])
        #expect(added(edited, renamedFrom: "orders").isEmpty)
        #expect(added(edited, renamedFrom: nil).contains("schema.missing_pk.purchases"))
        #expect(added(TableDesign(name: "orders", columns: edited.columns), renamedFrom: "orders").isEmpty)

        edited.columns.append(column("carrier_id"))
        edited.columns[0].isNullable = false
        // Only a table with a key can be referred to.
        current.addNode(GraphNode(id: "table:.carriers", kind: .table, name: "carriers"))
        current.addNode(GraphNode(id: "column:.carriers.id", kind: .column, name: "id",
                                  attrs: ["type": "int", "nullable": "false", "primaryKey": "true"]))
        current.addEdge(GraphEdge(src: "table:.carriers", dst: "column:.carriers.id", kind: .hasColumn))
        #expect(added(edited, renamedFrom: "orders") == ["schema.hidden_fk.purchases.carrier_id"])

        let renamed = MigrationPreviewAnalyzer.renaming("orders", to: "purchases", in: nil, of: current)
        #expect(renamed.nodes["table:.orders"] == nil && renamed.nodes["column:.orders.customer_id"] == nil)
        #expect(renamed.neighbors(of: "table:.purchases", direction: .outgoing) == ["column:.purchases.customer_id", "table:.customers"])
        #expect(renamed.nodeCount == current.nodeCount && renamed.edgeCount == current.edgeCount)
        let taken = MigrationPreviewAnalyzer.renaming("orders", to: "customers", in: nil, of: current)
        #expect(taken.nodes["table:.orders"] != nil)
    }

    @Test func applyingReplacesColumnsIndexesAndForeignKeys() {
        let current = baseGraph()
        let edited = TableDesign(
            name: "orders",
            columns: [column("id", pk: true, nullable: false), column("total", type: "numeric")],
            indexes: [IndexDesign(name: "orders_total_idx", columns: ["total"], isUnique: false)],
            foreignKeys: [ForeignKeyDesign(column: "customer_id", referencedTable: "customers", referencedColumn: "id")]
        )
        let hypothetical = MigrationPreviewAnalyzer.applying(edited, to: current)

        let columns = hypothetical.neighbors(of: "table:.orders", direction: .outgoing, kinds: [.hasColumn])
            .compactMap { hypothetical.nodes[$0]?.name }
        #expect(Set(columns) == ["id", "total"])

        let indexes = hypothetical.neighbors(of: "table:.orders", direction: .outgoing, kinds: [.hasIndex])
            .compactMap { hypothetical.nodes[$0]?.name }
        #expect(indexes == ["orders_total_idx"])

        #expect(hypothetical.edges.contains {
            $0.src == "table:.orders" && $0.dst == "table:.customers" && $0.kind == .references
        })
    }

    /// Two schemas can hold a table of the same name.
    @Test func aKeyPointsToTheSchemaItNames() {
        let edited = TableDesign(
            name: "orders", database: "sales", columns: [column("id", pk: true, nullable: false)],
            foreignKeys: [
                ForeignKeyDesign(column: "a", referencedSchema: "crm", referencedTable: "customers", referencedColumn: "id"),
                ForeignKeyDesign(column: "b", referencedTable: "customers", referencedColumn: "id"),
            ]
        )
        let hypothetical = MigrationPreviewAnalyzer.applying(edited, to: SchemaGraph())
        let targets = hypothetical.edges.filter { $0.kind == .references }.map(\.dst)
        #expect(Set(targets) == ["table:crm.customers", "table:sales.customers"])
    }

    @Test func riskLevelReflectsWorstSeverity() {
        #expect(MigrationPreviewAnalyzer.riskLevel(for: []) == .low)
        let warning = Insight(id: "x", severity: .warning, category: .schema, title: "t", detail: "d")
        #expect(MigrationPreviewAnalyzer.riskLevel(for: [warning]) == .medium)
        let critical = Insight(id: "y", severity: .critical, category: .schema, title: "t", detail: "d")
        #expect(MigrationPreviewAnalyzer.riskLevel(for: [warning, critical]) == .high)
    }
}
