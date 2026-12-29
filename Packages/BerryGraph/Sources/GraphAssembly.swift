import BerryStore
import Foundation

/// Builds a `SchemaGraph` from stored rows with the node ids, kinds and
/// attributes `SchemaGraphBuilder` gives the same objects.
struct GraphAssembly {
    var graph = SchemaGraph()

    mutating func addObject(database: String?, name: String, kind: String) {
        let nodeKind: NodeKind = kind == "view" ? .view : .table
        graph.addNode(GraphNode(
            id: GraphID.node(nodeKind, database: database, name: name), kind: nodeKind, name: name, database: database
        ))
    }

    /// Columns and indexes hang off the object's own node. For a view that
    /// is the view node, where `SchemaGraphBuilder` would hang them off a
    /// table node of the same name: the catalog harvest it served never read
    /// a view's columns, so it never had to tell the two apart.
    mutating func addDefinition(_ definition: SchemaDefinition, of object: SchemaObjectRecord) {
        let kind: NodeKind = object.kind == "view" ? .view : .table
        let ownerID = GraphID.node(kind, database: object.database, name: object.name)
        for column in definition.columns {
            let id = GraphID.node(.column, database: object.database, name: column.name, in: object.name)
            graph.addNode(GraphNode(
                id: id, kind: .column, name: column.name, database: object.database,
                attrs: ["type": column.type, "nullable": String(column.nullable), "primaryKey": String(column.primaryKey)]
            ))
            graph.addEdge(GraphEdge(src: ownerID, dst: id, kind: .hasColumn))
        }
        for index in definition.indexes {
            let id = GraphID.node(.index, database: object.database, name: index.name, in: object.name)
            graph.addNode(GraphNode(
                id: id, kind: .index, name: index.name, database: object.database,
                attrs: ["unique": String(index.unique), "columns": index.columns.joined(separator: ",")]
            ))
            graph.addEdge(GraphEdge(src: ownerID, dst: id, kind: .hasIndex))
        }
    }

    /// A foreign key is one edge between tables, whatever number of columns
    /// it has. An end the graph does not hold, such as a table outside the
    /// harvested schemas, gets a node of its own so the edge still counts in
    /// blast-radius and path queries.
    mutating func addKeys(_ pairs: [SchemaKeyPair]) {
        struct Key: Hashable {
            let source: ObjectKey
            let id: String
        }
        var places: [Key: Int] = [:]
        var keys: [[SchemaKeyPair]] = []
        for pair in pairs {
            // A pair without a key id is an unnamed key of an earlier
            // version, which nothing groups with another pair.
            guard !pair.keyID.isEmpty else {
                keys.append([pair])
                continue
            }
            let key = Key(source: ObjectKey(database: pair.ends.srcDatabase, name: pair.ends.srcName), id: pair.keyID)
            if let place = places[key] {
                keys[place].append(pair)
            } else {
                places[key] = keys.count
                keys.append([pair])
            }
        }
        for key in keys {
            let ends = key[0].ends
            graph.addEdge(GraphEdge(
                src: tableNode(database: ends.srcDatabase, name: ends.srcName),
                dst: tableNode(database: ends.dstDatabase, name: ends.dstName), kind: .references,
                pairs: key.sorted { $0.position < $1.position }.map {
                    ColumnPair(column: $0.ends.srcColumn, referencedColumn: $0.ends.dstColumn)
                }
            ))
        }
    }

    /// An edge from each view to every table and view it reads. A view the
    /// graph holds and `known` leaves out is marked as one whose sources are
    /// not known.
    mutating func addViewSources(_ known: [SchemaViewSources]) {
        var missing = Set(graph.nodes.values.lazy.filter { $0.kind == .view }.map(\.id))
        for entry in known {
            guard missing.remove(GraphID.node(.view, database: entry.view.database, name: entry.view.name)) != nil else { continue }
            let id = GraphID.node(.view, database: entry.view.database, name: entry.view.name)
            for source in entry.sources {
                let view = GraphID.node(.view, database: source.database, name: source.name)
                let target = graph.nodes[view] == nil ? tableNode(database: source.database, name: source.name) : view
                graph.addEdge(GraphEdge(src: id, dst: target, kind: .derivesFrom))
            }
        }
        graph.viewsWithUnknownSources = missing
    }

    /// Statistics name an object by namespace and name only; they are
    /// attached to the table or view of that name, and dropped when the graph
    /// holds neither.
    mutating func addStatistics(_ rows: [SchemaStatsRecord], watches: [SchemaIndexWatch]) {
        let watched = Dictionary(grouping: watches) { ObjectKey(database: $0.database, name: $0.table) }
        for row in rows {
            let candidates = [NodeKind.table, .view].map { GraphID.node($0, database: row.database, name: row.name) }
            guard let id = candidates.first(where: { graph.nodes[$0] != nil }), var node = graph.nodes[id] else { continue }
            node.attrs.merge(GraphReader.counterAttributes(of: row)) { _, new in new }
            graph.addNode(node)
            let uses = IndexUse.uses(GraphReader.indexCounters(of: row), watched[ObjectKey(database: row.database, name: row.name)] ?? [])
            for (name, use) in uses {
                let indexID = GraphID.node(.index, database: row.database, name: name, in: row.name)
                guard var index = graph.nodes[indexID] else { continue }
                index.attrs.merge(use.attributes) { _, new in new }
                graph.addNode(index)
            }
        }
    }

    private mutating func tableNode(database: String?, name: String) -> String {
        let id = GraphID.node(.table, database: database, name: name)
        if graph.nodes[id] == nil {
            graph.addNode(GraphNode(id: id, kind: .table, name: name, database: database))
        }
        return id
    }
}
