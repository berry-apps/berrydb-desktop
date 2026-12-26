import BerryDriverKit
import BerryGraph
import BerryStore

/// A table or view of the stored schema, as Graph Explorer lists it.
public struct GraphObject: Identifiable, Hashable, Sendable {
    /// The id of its node, which differs between a table and a view of one
    /// name and between two schemas.
    public let id: String
    public let name: String
    public let database: String?
    public let isView: Bool
    /// The name, with its schema where another object has the same name.
    public let title: String

    var key: SchemaObjectKey { SchemaObjectKey(database: database, name: name, kind: isView ? "view" : "table") }

    /// Every table and view of `graph` by name.
    static func all(in graph: SchemaGraph) -> [GraphObject] {
        let titles = Titles(graph)
        return graph.nodes.values.filter(\.isTableOrView).map(titles.object)
            .sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    fileprivate struct Titles {
        private let shared: Set<String>

        init(_ graph: SchemaGraph) {
            var seen: Set<String> = []
            shared = Set(graph.nodes.values.lazy.filter(\.isTableOrView).map(\.name).filter { !seen.insert($0).inserted })
        }

        func object(_ node: GraphNode) -> GraphObject {
            var title = node.name
            if shared.contains(node.name), let database = node.database { title = "\(database).\(node.name)" }
            return GraphObject(
                id: node.id, name: node.name, database: node.database, isView: node.kind == .view, title: title
            )
        }
    }
}

extension GraphNode {
    fileprivate var isTableOrView: Bool { kind == .table || kind == .view }
}

/// Dependency overview for one table or view over the stored schema graph
/// (Graph Explorer).
public struct TableGraphOverview: Sendable, Equatable {
    /// A table or view on the other end, once, with every foreign key that
    /// joins the two. A view that reads a table is joined to it by no key.
    public struct Dependency: Identifiable, Hashable, Sendable {
        public let object: GraphObject
        public let keys: [[ColumnPair]]
        public var id: String { object.id }
    }

    public let object: GraphObject
    /// What this one refers to or, as a view, reads.
    public let dependsOn: [Dependency]
    /// What directly refers to this one or reads it.
    public let dependents: [Dependency]
    /// Everything that would be affected if this one changed (transitive).
    public let blastRadius: [GraphObject]
    /// False for a view for which it is not known what it reads.
    public let sourcesKnown: Bool
    /// Other views for which that is not known. Any of them may belong in
    /// `dependents` and `blastRadius`.
    public let viewsNotKnown: Int

    /// Nil when `graph` holds no table or view with the node id `id`.
    init?(of id: String, in graph: SchemaGraph) {
        guard let node = graph.nodes[id], node.isTableOrView else { return nil }
        let titles = GraphObject.Titles(graph)
        func dependencies(_ direction: SchemaGraph.Direction) -> [Dependency] {
            var keys: [String: [[ColumnPair]]] = [:]
            for edge in graph.edges(of: id, direction: direction, kinds: [.references]) {
                keys[direction == .outgoing ? edge.dst : edge.src, default: []].append(edge.pairs)
            }
            return graph.dependencies(of: id, direction: direction).map {
                Dependency(object: titles.object($0), keys: keys[$0.id] ?? [])
            }
        }
        object = titles.object(node)
        dependsOn = dependencies(.outgoing)
        dependents = dependencies(.incoming)
        blastRadius = graph.impacted(by: id).map(titles.object)
        sourcesKnown = !graph.viewsWithUnknownSources.contains(id)
        viewsNotKnown = graph.viewsWithUnknownSources.subtracting([id]).count
    }
}
