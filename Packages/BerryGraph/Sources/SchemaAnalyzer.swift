import BerryDiagram
import BerryDriverKit
import Foundation

/// Structural analysis over the DSG: circular
/// dependencies, tables without a primary key, columns that look like foreign
/// keys but aren't constrained, and all-nullable tables. Pure — reads only the
/// harvested graph, no DBMS access.
public enum SchemaAnalyzer {
    public static func analyze(_ graph: SchemaGraph) -> [Insight] {
        circularDependencies(graph)
            + missingPrimaryKeys(graph)
            + hiddenForeignKeys(graph)
            + allNullableTables(graph)
    }

    // MARK: - Rules

    private static func circularDependencies(_ graph: SchemaGraph) -> [Insight] {
        graph.circularDependencies().map { cycle in
            let names = cycle.compactMap { graph.nodes[$0]?.name }.sorted()
            let first = cycle.first.flatMap { graph.nodes[$0] }
            return Insight(
                id: "schema.cycle.\(names.joined(separator: "-"))",
                severity: .warning, category: .schema,
                title: "Circular foreign-key dependency",
                detail: "Tables form a reference cycle: \(names.joined(separator: " → ")). "
                    + "Cycles complicate inserts, deletes, and migration ordering.",
                targetNode: cycle.first, targetName: first?.name, targetSchema: first?.database
            )
        }
    }

    private static func missingPrimaryKeys(_ graph: SchemaGraph) -> [Insight] {
        tables(graph).compactMap { table in
            let cols = columns(of: table, in: graph)
            guard !cols.isEmpty, !cols.contains(where: { $0.attrs["primaryKey"] == "true" }) else { return nil }
            return Insight(
                id: "schema.missing_pk.\(table.name)",
                severity: .warning, category: .schema,
                title: "Table \(table.name) has no primary key",
                detail: "\(table.name) has no primary-key column. A primary key is needed for reliable "
                    + "row identity, replication, and safe edits.",
                targetNode: table.id, targetName: table.name, targetSchema: table.database
            )
        }
    }

    /// A column whose name and type lead to the key of another table, without
    /// a foreign key, by the rule that a diagram draws its dashed lines with.
    private static func hiddenForeignKeys(_ graph: SchemaGraph) -> [Insight] {
        func ref(_ table: GraphNode) -> TableRef { TableRef(database: table.database, name: table.name) }
        let nodes = Self.tables(graph)
        let ids = Dictionary(nodes.map { (ref($0), $0.id) }, uniquingKeysWith: { first, _ in first })
        let tables = nodes.map { table in
            let columns = Self.columns(of: table, in: graph).map {
                DiagramColumn(
                    name: $0.name, type: $0.attrs["type"] ?? "", isNullable: true, isPrimaryKey: $0.attrs["primaryKey"] == "true", isForeignKey: false
                )
            }
            return DiagramTable(id: DiagramNodeID(ref(table)), ref: ref(table), columns: columns, state: .loaded)
        }
        let keys = graph.edges.compactMap { edge -> ForeignKeyConstraint? in
            guard edge.kind == .references, let column = edge.attrs["column"], let child = graph.nodes[edge.src],
                  let parent = graph.nodes[edge.dst] else { return nil }
            let pair = ForeignKeyConstraint.Pair(column: column, referencedColumn: edge.attrs["referencedColumn"])
            return ForeignKeyConstraint(source: ref(child), target: ref(parent), ordinal: 0, pairs: [pair], isEnforced: nil, isValidated: nil)
        }
        // Only a cancelled task makes it throw.
        return ((try? LikelyRelationships.find(in: tables, besides: keys)) ?? []).map(\.constraint).map { key in
            let (table, column) = (key.source, key.pairs[0].column)
            return Insight(
                id: "schema.hidden_fk.\(table.name).\(column)",
                severity: .info, category: .schema,
                title: "Possible missing foreign key: \(table.name).\(column)",
                detail: "\(column) looks like it references \(key.target.name), but no foreign key "
                    + "enforces it. An unconstrained relationship allows orphaned rows.",
                targetNode: ids[table], targetName: table.name, targetSchema: table.database
            )
        }
    }

    private static func allNullableTables(_ graph: SchemaGraph) -> [Insight] {
        tables(graph).compactMap { table in
            let cols = columns(of: table, in: graph)
            guard cols.count >= 2, cols.allSatisfy({ $0.attrs["nullable"] == "true" }) else { return nil }
            return Insight(
                id: "schema.all_nullable.\(table.name)",
                severity: .info, category: .schema,
                title: "Table \(table.name) has no NOT NULL columns",
                detail: "Every column in \(table.name) is nullable; required fields left nullable let "
                    + "incomplete rows through.",
                targetNode: table.id, targetName: table.name, targetSchema: table.database
            )
        }
    }

    // MARK: - Helpers

    private static func tables(_ graph: SchemaGraph) -> [GraphNode] {
        graph.nodes.values.filter { $0.kind == .table }.sorted { $0.name < $1.name }
    }

    private static func columns(of table: GraphNode, in graph: SchemaGraph) -> [GraphNode] {
        graph.neighbors(of: table.id, direction: .outgoing, kinds: [.hasColumn]).compactMap { graph.nodes[$0] }
    }
}
