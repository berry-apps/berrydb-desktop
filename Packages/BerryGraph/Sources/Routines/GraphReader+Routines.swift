import BerryDriverKit
import BerryStore
import Foundation

extension GraphReader {
    /// The table graph with the routines, and with an edge from each routine
    /// or view to what it reads, writes, uses or calls. A name that is only
    /// mentioned in a text has none.
    ///
    /// Apart from `tableGraph`, whose numbers of dependencies are shown and
    /// given to other programs. An edge that was found in a text and that the
    /// server does not tell has the attribute `basis` with the value `text`.
    /// The views for which the server tells no sources stay in
    /// `viewsWithUnknownSources`, also when their text named some.
    public func routineGraph(profileID: UUID) throws -> SchemaGraph {
        let tables = try tableGraph(profileID: profileID)
        guard let catalog = try RoutineReader(store: store).catalog(profileID: profileID) else { return tables }
        return tables.adding(catalog)
    }
}

extension SchemaGraph {
    func adding(_ catalog: RoutineCatalog) -> SchemaGraph {
        var graph = self
        // A trigger hangs off its table: two tables can each have one of a name.
        func routineNode(_ id: RoutineID) -> String {
            GraphID.node(id.kind.node, database: id.database ?? id.table?.database, name: id.name, in: id.table?.name)
        }
        func tableNode(_ table: TableRef) -> String {
            let view = GraphID.node(.view, database: table.database, name: table.name)
            if graph.nodes[view] != nil { return view }
            let id = GraphID.node(.table, database: table.database, name: table.name)
            if graph.nodes[id] == nil { graph.addNode(GraphNode(id: id, kind: .table, name: table.name, database: table.database)) }
            return id
        }
        for routine in catalog.routines {
            graph.addNode(GraphNode(
                id: routineNode(routine.id), kind: routine.id.kind.node, name: routine.id.name, database: routine.id.database ?? routine.id.table?.database,
                attrs: ["read_in_full": String(routine.uses.isReadInFull)]
            ))
        }

        struct Edge: Hashable {
            let source: String
            let target: String
            let kind: EdgeKind
        }
        var seen = Set<Edge>()
        func add(_ source: String, _ target: String, _ kind: EdgeKind, isOfText: Bool) {
            guard seen.insert(Edge(source: source, target: target, kind: kind)).inserted else { return }
            graph.addEdge(GraphEdge(src: source, dst: target, kind: kind, attrs: isOfText ? ["basis": "text"] : [:]))
        }
        for routine in catalog.routines {
            // The rows of the server come first, so they give an edge its basis.
            for use in routine.uses.uses {
                let isOfText = use.basis == .text
                switch (use.target, use.action) {
                case (_, .named): break
                case (.object(let table), let action): add(routineNode(routine.id), tableNode(table), action.edge, isOfText: isOfText)
                case (.routine(let called), _):
                    guard graph.nodes[routineNode(called)] != nil else { break }
                    add(routineNode(routine.id), routineNode(called), .calls, isOfText: isOfText)
                default: break
                }
            }
            for case .view(let view) in routine.callers { add(tableNode(view), routineNode(routine.id), .calls, isOfText: true) }
        }
        for entry in catalog.viewSources where catalog.viewsReadFromText.contains(entry.view) {
            for source in entry.sources { add(tableNode(entry.view), tableNode(source), .derivesFrom, isOfText: true) }
        }
        return graph
    }
}

extension RoutineID.Kind {
    fileprivate var node: NodeKind {
        switch self {
        // An aggregate is a function to whoever calls it.
        case .function, .aggregate: .function
        case .procedure: .procedure
        case .trigger: .trigger
        }
    }
}

extension RoutineUse.Action {
    fileprivate var edge: EdgeKind {
        switch self {
        case .reads: .reads
        case .writes: .writes
        // Whatever is called and is no routine is not known better.
        case .uses, .named, .calls: .uses
        }
    }
}
