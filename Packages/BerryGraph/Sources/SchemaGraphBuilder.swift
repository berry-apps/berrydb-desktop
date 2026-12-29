import BerryDiagram
import BerryDriverKit
import Foundation

/// Builds the structural DSG from harvested schema metadata
/// tables/views become nodes, columns and indexes hang off them,
/// and foreign keys become `references` edges. Workload/plan/migration edges are
/// added by the harvesters in a later pass. Pure — the caller fetches
/// `TableDetail`s (via `SchemaCatalog`) and passes them in.
public enum SchemaGraphBuilder {
    public static func build(
        objects: [SchemaObject],
        details: [TableRef: TableDetail]
    ) -> SchemaGraph {
        var graph = SchemaGraph()

        // Table + view nodes.
        for object in objects where object.kind == .table || object.kind == .view {
            let kind: NodeKind = object.kind == .view ? .view : .table
            graph.addNode(GraphNode(
                id: GraphID.node(kind, database: object.database, name: object.name),
                kind: kind, name: object.name, database: object.database
            ))
        }

        for (ref, detail) in details {
            let tableID = GraphID.node(.table, database: ref.database, name: ref.name)
            // Ensure the table node exists even if it wasn't in `objects`.
            addTable(ref, to: &graph)
            for column in detail.columns {
                addColumn(column.name, column.declaredType, isNullable: column.isNullable, isPrimaryKey: column.isPrimaryKey, of: ref, to: &graph)
            }

            for index in detail.indexes {
                let indexID = GraphID.node(.index, database: ref.database, name: index.name, in: ref.name)
                graph.addNode(GraphNode(
                    id: indexID, kind: .index, name: index.name, database: ref.database,
                    attrs: ["unique": String(index.isUnique), "columns": index.columns.joined(separator: ",")]
                ))
                graph.addEdge(GraphEdge(src: tableID, dst: indexID, kind: .hasIndex))
            }

            for fk in detail.foreignKeys {
                // A referenced table not in `objects` still gets a stub node so
                // the reference edge is meaningful for blast-radius queries.
                let parentID = addTable(TableRef(database: fk.referencedSchema ?? ref.database, name: fk.referencedTable), to: &graph)
                graph.addEdge(GraphEdge(
                    src: tableID, dst: parentID, kind: .references,
                    pairs: [ColumnPair(column: fk.column, referencedColumn: fk.referencedColumn)]
                ))
            }
        }

        return graph
    }

    /// The tables of a diagram with their columns and the foreign keys that
    /// are declared, for the findings of `SchemaAnalyzer` about them. A key
    /// whose parent the server did not name has no edge. A diagram knows no
    /// indexes, so `IndexAdvisor` has nothing to read in it, and a view in it
    /// counts as a table.
    public static func build(_ model: DiagramModel) -> SchemaGraph {
        var graph = SchemaGraph()
        for table in model.tables {
            addTable(table.ref, to: &graph)
            for column in table.columns {
                addColumn(column.name, column.type, isNullable: column.isNullable, isPrimaryKey: column.isPrimaryKey, of: table.ref, to: &graph)
            }
        }
        for key in model.relationships.map(\.constraint) where key.isTargetKnown {
            graph.addEdge(GraphEdge(
                src: addTable(key.source, to: &graph), dst: addTable(key.target, to: &graph), kind: .references,
                pairs: key.pairs.map { ColumnPair(column: $0.column, referencedColumn: $0.referencedColumn ?? "") }
            ))
        }
        return graph
    }

    @discardableResult
    private static func addTable(_ ref: TableRef, to graph: inout SchemaGraph) -> String {
        let id = GraphID.node(.table, database: ref.database, name: ref.name)
        if graph.nodes[id] == nil { graph.addNode(GraphNode(id: id, kind: .table, name: ref.name, database: ref.database)) }
        return id
    }

    private static func addColumn(
        _ name: String, _ type: String, isNullable: Bool, isPrimaryKey: Bool, of table: TableRef, to graph: inout SchemaGraph
    ) {
        let id = GraphID.node(.column, database: table.database, name: name, in: table.name)
        graph.addNode(GraphNode(
            id: id, kind: .column, name: name, database: table.database,
            attrs: ["type": type, "nullable": String(isNullable), "primaryKey": String(isPrimaryKey)]
        ))
        graph.addEdge(GraphEdge(src: GraphID.node(.table, database: table.database, name: table.name), dst: id, kind: .hasColumn))
    }
}
