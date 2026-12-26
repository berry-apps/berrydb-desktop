import BerryCore
import BerryDriverKit
import Foundation

/// Runs the Schema/Index Analyzer rule engine against a
/// hypothetical version of the DSG where one table's design has been replaced
/// by an edited `TableDesign` — before any DDL runs ("Migration Preview
/// Analyzer"). Pure — never touches the DBMS; the
/// caller supplies the already-harvested graph (e.g. from `GraphReader`).
public enum MigrationPreviewAnalyzer {
    /// Aggregate risk for a set of findings, for a one-line "Overall Risk"
    /// summary (the `07.md #3` example) — derived straight from severity, not
    /// a separate signal.
    public enum RiskLevel: String, Sendable, Equatable {
        case low, medium, high
    }

    /// Findings the edit would introduce, compared against the current graph
    /// unchanged — so the reviewer sees only what THIS migration adds, not
    /// pre-existing schema debt. `design.name` identifies the table being
    /// edited; a design whose name doesn't match any table in `current` is
    /// treated as a new table. `oldName` is the name of the table in
    /// `current` when the design gives it another one. A finding is known by
    /// the name of its table, so without it a rename would bring back every
    /// old finding of the table as a new one.
    public static func preview(
        current: SchemaGraph, editing design: TableDesign, renamedFrom oldName: String? = nil, dialect: DriverID
    ) -> [Insight] {
        let current = oldName.map { renaming($0, to: design.name, in: design.database, of: current) } ?? current
        let baseline = Set(InsightEngine.analyze(current, dialect: dialect).map(\.id))
        let hypothetical = applying(design, to: current)
        return InsightEngine.analyze(hypothetical, dialect: dialect)
            .filter { !baseline.contains($0.id) }
    }

    public static func riskLevel(for insights: [Insight]) -> RiskLevel {
        if insights.contains(where: { $0.severity == .critical }) { return .high }
        if insights.contains(where: { $0.severity == .warning }) { return .medium }
        return .low
    }

    /// `graph` with a table under another name, together with its columns and
    /// indexes, whose ids hold that of the table. Unchanged when there is no
    /// such table or the new name is taken.
    static func renaming(_ old: String, to new: String, in database: String?, of graph: SchemaGraph) -> SchemaGraph {
        let oldID = GraphID.node(.table, database: database, name: old)
        let newID = GraphID.node(.table, database: database, name: new)
        guard let table = graph.nodes[oldID], graph.nodes[newID] == nil else { return graph }
        var renamed = [oldID: GraphNode(id: newID, kind: table.kind, name: new, database: table.database, attrs: table.attrs)]
        for id in graph.neighbors(of: oldID, direction: .outgoing, kinds: [.hasColumn, .hasIndex]) {
            guard let part = graph.nodes[id] else { continue }
            let partID = GraphID.node(part.kind, database: database, name: part.name, in: new)
            renamed[id] = GraphNode(id: partID, kind: part.kind, name: part.name, database: part.database, attrs: part.attrs)
        }
        var result = SchemaGraph()
        result.reserveCapacity(nodes: graph.nodeCount, edges: graph.edgeCount)
        for (id, node) in graph.nodes { result.addNode(renamed[id] ?? node) }
        for edge in graph.edges {
            result.addEdge(GraphEdge(
                src: renamed[edge.src]?.id ?? edge.src, dst: renamed[edge.dst]?.id ?? edge.dst, kind: edge.kind,
                weight: edge.weight, attrs: edge.attrs
            ))
        }
        return result
    }

    /// Replaces `design.name`'s columns/indexes/foreign keys in `graph` with
    /// the edited design, using the same node/edge shape `SchemaGraphBuilder`
    /// produces from a harvested `TableDetail`.
    static func applying(_ design: TableDesign, to graph: SchemaGraph) -> SchemaGraph {
        var result = graph
        let tableID = GraphID.node(.table, database: design.database, name: design.name)
        if result.nodes[tableID] == nil {
            result.addNode(GraphNode(id: tableID, kind: .table, name: design.name, database: design.database))
        }

        for child in result.neighbors(of: tableID, direction: .outgoing, kinds: [.hasColumn, .hasIndex]) {
            result.removeNode(child)
        }
        result.removeEdges(from: tableID, kind: .references)

        for column in design.columns where !column.name.trimmingCharacters(in: .whitespaces).isEmpty {
            let columnID = GraphID.node(.column, database: design.database, name: column.name, in: design.name)
            result.addNode(GraphNode(
                id: columnID, kind: .column, name: column.name, database: design.database,
                attrs: [
                    "type": column.type,
                    "nullable": String(column.isNullable),
                    "primaryKey": String(column.isPrimaryKey),
                ]
            ))
            result.addEdge(GraphEdge(src: tableID, dst: columnID, kind: .hasColumn))
        }

        for index in design.indexes where !index.name.trimmingCharacters(in: .whitespaces).isEmpty {
            let indexID = GraphID.node(.index, database: design.database, name: index.name, in: design.name)
            result.addNode(GraphNode(
                id: indexID, kind: .index, name: index.name, database: design.database,
                attrs: ["unique": String(index.isUnique), "columns": index.columns.joined(separator: ",")]
            ))
            result.addEdge(GraphEdge(src: tableID, dst: indexID, kind: .hasIndex))
        }

        for fk in design.foreignKeys
        where !fk.column.trimmingCharacters(in: .whitespaces).isEmpty
            && !fk.referencedTable.trimmingCharacters(in: .whitespaces).isEmpty {
            let parentSchema = fk.referencedSchema ?? design.database
            let parentID = GraphID.node(.table, database: parentSchema, name: fk.referencedTable)
            if result.nodes[parentID] == nil {
                result.addNode(GraphNode(id: parentID, kind: .table, name: fk.referencedTable, database: parentSchema))
            }
            for pair in fk.pairs {
                result.addEdge(GraphEdge(
                    src: tableID, dst: parentID, kind: .references,
                    attrs: ["column": pair.column, "referencedColumn": pair.referencedColumn]
                ))
            }
        }

        return result
    }
}
