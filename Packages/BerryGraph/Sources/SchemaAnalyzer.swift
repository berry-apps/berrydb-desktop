import BerryDiagram
import BerryDriverKit
import Foundation

/// Structural analysis over the DSG: circular
/// dependencies, tables without a primary key, columns that look like foreign
/// keys but aren't constrained, and all-nullable tables. Pure — reads only the
/// harvested graph, no DBMS access.
public enum SchemaAnalyzer {
    /// - Parameter findsHiddenKeys: false for the findings about what is
    ///   declared alone. It leaves out the search for columns that look like
    ///   foreign keys, which compares the names of all tables.
    public static func analyze(_ graph: SchemaGraph, findsHiddenKeys: Bool = true) -> [Insight] {
        circularDependencies(graph)
            + missingPrimaryKeys(graph)
            + (findsHiddenKeys ? hiddenForeignKeys(graph) : [])
            + allNullableTables(graph)
    }

    // MARK: - Rules

    private static func circularDependencies(_ graph: SchemaGraph) -> [Insight] {
        graph.circularDependencies().map { cycle in
            let tables = cycle.compactMap { graph.nodes[$0] }
                .sorted { ($0.name, $0.database ?? "") < ($1.name, $1.database ?? "") }
            let names = tables.map(\.name)
            let ids = cycleIDs(of: tables.map { TableRef(database: $0.database, name: $0.name) })
            let first = cycle.first.flatMap { graph.nodes[$0] }
            return Insight(
                id: ids[0], severity: .warning, category: .schema,
                title: "Circular foreign-key dependency",
                detail: "Tables form a reference cycle: \(names.joined(separator: " → ")). "
                    + "Cycles complicate inserts, deletes, and migration ordering.",
                targetNode: cycle.first, targetName: first?.name, targetSchema: first?.database
            )
        }
    }

    /// Those of `Insight.ids(rule:about:in:)` for tables in the order of their
    /// names. A cycle can go through several schemas, so each name has its own.
    static func cycleIDs(of tables: [TableRef]) -> [String] {
        let qualified = tables.map { table in table.database.map { "\($0).\(table.name)" } ?? table.name }
        let ids = [qualified, tables.map(\.name)].map { "schema.cycle.\($0.joined(separator: "-"))" }
        return ids[0] == ids[1] ? [ids[0]] : ids
    }

    private static func missingPrimaryKeys(_ graph: SchemaGraph) -> [Insight] {
        tables(graph).compactMap { table in
            let cols = columns(of: table, in: graph)
            guard !cols.isEmpty, !cols.contains(where: { $0.attrs["primaryKey"] == "true" }) else { return nil }
            return Insight(
                rule: "schema.missing_pk", about: table.name, in: table.database,
                severity: .warning, category: .schema,
                title: "Table \(table.name) has no primary key",
                detail: "\(table.name) has no primary-key column. A primary key is needed for reliable "
                    + "row identity, replication, and safe edits.",
                targetNode: table.id, targetName: table.name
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
            guard edge.kind == .references, !edge.pairs.isEmpty, let child = graph.nodes[edge.src],
                  let parent = graph.nodes[edge.dst] else { return nil }
            let pairs = edge.pairs.map { ForeignKeyConstraint.Pair(column: $0.column, referencedColumn: $0.referencedColumn) }
            return ForeignKeyConstraint(source: ref(child), target: ref(parent), ordinal: 0, pairs: pairs, isEnforced: nil, isValidated: nil)
        }
        // Only a cancelled task makes it throw. An insight is about one column.
        let found = (try? LikelyRelationships.find(in: tables, besides: keys, ofOneColumn: true)) ?? []
        return found.map(\.constraint).map { key in
            let (table, column) = (key.source, key.pairs[0].column)
            return Insight(
                rule: "schema.hidden_fk", about: "\(table.name).\(column)", in: table.database,
                severity: .info, category: .schema,
                title: "Possible missing foreign key: \(table.name).\(column)",
                detail: "\(column) looks like it references \(key.target.name), but no foreign key "
                    + "enforces it. An unconstrained relationship allows orphaned rows.",
                targetNode: ids[table], targetName: table.name
            )
        }
    }

    private static func allNullableTables(_ graph: SchemaGraph) -> [Insight] {
        tables(graph).compactMap { table in
            let cols = columns(of: table, in: graph)
            guard cols.count >= 2, cols.allSatisfy({ $0.attrs["nullable"] == "true" }) else { return nil }
            return Insight(
                rule: "schema.all_nullable", about: table.name, in: table.database,
                severity: .info, category: .schema,
                title: "Table \(table.name) has no NOT NULL columns",
                detail: "Every column in \(table.name) is nullable; required fields left nullable let "
                    + "incomplete rows through.",
                targetNode: table.id, targetName: table.name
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
