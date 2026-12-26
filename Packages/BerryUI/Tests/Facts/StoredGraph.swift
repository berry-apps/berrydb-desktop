@testable import BerryGraph

/// A stored schema with two tables of one name, a table that refers to one of
/// them, and a view of which it is not known what it reads.
enum StoredGraph {
    static let usersAndOrders: SchemaGraph = {
        var graph = SchemaGraph()
        let objects: [(kind: NodeKind, schema: String, name: String)] = [
            (.table, "app", "orders"), (.table, "app", "users"), (.table, "audit", "users"), (.view, "audit", "totals"),
        ]
        for (kind, schema, name) in objects {
            graph.addNode(GraphNode(id: id(kind, schema, name), kind: kind, name: name, database: schema))
        }
        graph.addEdge(GraphEdge(
            src: id(.table, "app", "orders"), dst: id(.table, "app", "users"), kind: .references,
            pairs: [ColumnPair(column: "user_id", referencedColumn: "id")]
        ))
        graph.viewsWithUnknownSources = [id(.view, "audit", "totals")]
        return graph
    }()

    static func id(_ kind: NodeKind, _ schema: String, _ name: String) -> String { "\(kind.rawValue):\(schema).\(name)" }
}
