import BerryDiagram
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// Which tables of a connection a diagram shows.
public enum MCPDiagramScope: Equatable, Sendable {
    /// The tables of one schema, or every table when it is nil.
    case schema(String?)
    case tables([String])
    /// A table and those up to `distance` foreign keys away from it, in
    /// either direction.
    case around(String, distance: Int)
}

public enum MCPDiagramFormat: String, CaseIterable, Sendable {
    case mermaid, dbml
    /// Plain words, table by table.
    case text
}

/// A diagram as text.
public struct MCPDiagram: Encodable, Equatable, Sendable {
    public let format: String
    public let detail: String
    public let diagram: String
    public let tableCount: Int
    /// Foreign keys between two tables of the diagram.
    public let relationshipCount: Int
    /// What the diagram does not show, and how sure it is of what it does.
    public let notes: [String]
}

extension MCPMetadataService {
    /// Most tables of one diagram. A larger one is refused rather than cut,
    /// since a cut one cannot be told from a whole one once it is in a
    /// document.
    static let maximumDiagramTables = 200
    /// Longest text of one diagram, in bytes. Claude Code puts a result of
    /// more than 50,000 characters into a file instead of the conversation
    /// (https://code.claude.com/docs/en/mcp#mcp-output-limits-and-warnings),
    /// and Mermaid draws no longer text by default. The rest is for the
    /// notes and the escapes of JSON.
    static let maximumDiagramBytes = 45_000
    /// Most names a note lists.
    private static let maximumNotedNames = 20

    /// Tables of one connection and the foreign keys between them, written by
    /// the same code as the text the app exports.
    ///
    /// A scope with more than `maximumDiagramTables` tables, or whose text is
    /// longer than `maximumDiagramBytes`, is an error that says how many
    /// tables it has and how to ask for fewer.
    public func diagram(
        in project: MCPVerifiedProject, connectionID: UUID, scope: MCPDiagramScope, format: MCPDiagramFormat, detail: DiagramDetail
    ) throws -> MCPAnswer<MCPDiagram> {
        try requireAssigned(connectionID, in: project)
        let state = try reader.state(profileID: connectionID)
        guard state.objectCount > 0 else { throw MCPMetadataError.noSnapshot }
        let stored = try reader.objectKeys(profileID: connectionID)
        let graph = try cache?.graph(profileID: connectionID) ?? reader.tableGraph(profileID: connectionID)

        let chosen = try Self.objects(in: scope, of: stored, graph: graph)
        guard chosen.count <= Self.maximumDiagramTables else {
            throw MCPMetadataError.invalidArgument(
                "This scope has \(chosen.count) tables, and one diagram holds at most \(Self.maximumDiagramTables). "
                    + Self.howToNarrow(scope, chosen)
            )
        }
        let read = try reader.diagram(profileID: connectionID, of: chosen)
        let written: WrittenDiagram = switch format {
        case .mermaid: MermaidWriter.text(of: read.model, detail: detail)
        case .dbml: DBMLWriter.text(of: read.model, detail: detail)
        case .text: PlainTextWriter.text(of: read.model, detail: detail)
        }
        let size = written.text.utf8.count
        guard size <= Self.maximumDiagramBytes else {
            let less = detail == .all ? "Ask for detail keys or names. " : ""
            throw MCPMetadataError.invalidArgument(
                "The diagram of these \(chosen.count) tables takes \(size / 1_000) KB, and one answer holds at most "
                    + "\(Self.maximumDiagramBytes / 1_000) KB. " + less + Self.howToNarrow(scope, chosen)
            )
        }

        let shown = Set(read.model.tables.map(\.id))
        let diagram = MCPDiagram(
            format: format.rawValue, detail: detail.rawValue, diagram: written.text, tableCount: read.model.tables.count,
            relationshipCount: read.model.relationships.count { shown.contains($0.parent) },
            notes: Self.notes(on: read, losses: written.losses, scope: scope, chosen: chosen, stored: stored, graph: graph)
        )
        return MCPAnswer(value: diagram, checkedAt: state.checkedAt, stale: state.stale)
    }

    // MARK: Which tables

    private static func objects(
        in scope: MCPDiagramScope, of stored: [SchemaObjectKey], graph: SchemaGraph
    ) throws -> [SchemaObjectKey] {
        let known = Set(stored)
        switch scope {
        case .schema(let name):
            let everything = try objects(ofSchema: name, in: stored)
            let tables = everything.filter { $0.kind == "table" }
            guard !tables.isEmpty else {
                throw MCPMetadataError.notFound("There is no table in this scope, only \(count(everything.count, "view")).")
            }
            return tables
        case .tables(let names):
            let lookup = StrictLookup(graph)
            var chosen: [SchemaObjectKey] = [], seen: Set<SchemaObjectKey> = []
            for name in names {
                let object = key(of: try node(name, lookup, in: graph, known: known))
                if seen.insert(object).inserted { chosen.append(object) }
            }
            return chosen
        case .around(let name, let distance):
            let start = try node(name, StrictLookup(graph), in: graph, known: known)
            var chosen = [key(of: start)], seen: Set<String> = [start.id], last = [start.id]
            for _ in 0..<distance {
                var next: [String] = []
                for id in last {
                    let parents = graph.neighbors(of: id, direction: .outgoing, kinds: [.references])
                    let children = graph.neighbors(of: id, direction: .incoming, kinds: [.references])
                    for other in parents + children where !seen.contains(other) {
                        seen.insert(other)
                        // A parent outside the harvested schemas has a node
                        // and nothing to show.
                        guard let found = graph.nodes[other].map(key), known.contains(found) else { continue }
                        chosen.append(found)
                        next.append(other)
                    }
                }
                last = next
            }
            return chosen
        }
    }

    private static func objects(ofSchema name: String?, in stored: [SchemaObjectKey]) throws -> [SchemaObjectKey] {
        guard let name else { return stored }
        let exact = stored.filter { $0.database == name }
        if !exact.isEmpty { return exact }
        let folded = stored.filter { $0.database?.lowercased() == name.lowercased() }
        if Set(folded.map(\.database)).count == 1 { return folded }
        let schemas = Set(stored.compactMap(\.database)).sorted()
        guard !schemas.isEmpty else { throw MCPMetadataError.notFound("This connection has no schemas. Leave schema out.") }
        throw MCPMetadataError.notFound("No schema '\(name)' in the stored schema. It has: \(list(schemas))")
    }

    /// The one stored table or view `name` stands for.
    private static func node(
        _ name: String, _ lookup: StrictLookup, in graph: SchemaGraph, known: Set<SchemaObjectKey>
    ) throws -> GraphNode {
        let found = lookup.matches(name)
        if found.count > 1 { throw MCPMetadataError.notFound(ambiguityMessage(for: name, in: graph)) }
        guard let node = found.first, known.contains(key(of: node)) else {
            throw MCPMetadataError.notFound("No table '\(name)' in the stored schema. berrydb_search_schema finds names.")
        }
        return node
    }

    private static func key(of node: GraphNode) -> SchemaObjectKey {
        SchemaObjectKey(database: node.database, name: node.name, kind: node.kind.rawValue)
    }

    private static func howToNarrow(_ scope: MCPDiagramScope, _ chosen: [SchemaObjectKey]) -> String {
        let byName = "name at most \(maximumObjectNames) tables, or give one table and a distance."
        switch scope {
        case .around(_, let distance):
            return distance > 1 ? "Give a distance below \(distance), or name the tables." : "Name the tables instead."
        case .tables: return "Name fewer tables."
        case .schema(let name):
            let schemas = Dictionary(grouping: chosen, by: { $0.database ?? "" }).mapValues(\.count)
            guard name == nil, schemas.count > 1 else { return "To narrow it, " + byName }
            let largest = schemas.sorted { ($1.value, $0.key) < ($0.value, $1.key) }
            return "Give one schema (\(list(largest.map { "\($0.key): \($0.value)" }))), " + byName
        }
    }

    // MARK: Notes

    private static func notes(
        on read: GraphReader.StoredDiagram, losses: [TextLoss], scope: MCPDiagramScope, chosen: [SchemaObjectKey],
        stored: [SchemaObjectKey], graph: SchemaGraph
    ) -> [String] {
        let model = read.model, shown = Set(model.tables.map(\.id))
        var notes: [String] = []
        let partial = model.tables.filter { model.tablesWithHiddenKeys.contains($0.id) }.map { PlainTextWriter.name(of: $0.ref) }
        if !partial.isEmpty {
            notes.append(
                "These tables can have foreign keys that are not drawn, because the account of this connection cannot see all of their columns: "
                    + "\(list(partial))."
            )
        } else if model.relationships.isEmpty {
            notes.append("No relationships are declared: none of these tables has a foreign key.")
        }
        let hidden = model.relationships.count { !$0.constraint.isTargetKnown }
        if hidden > 0 { notes.append("Foreign keys to a table that the account of this connection may not see: \(hidden).") }
        let leaving = model.relationships.filter { $0.constraint.isTargetKnown && !shown.contains($0.parent) }
        if !leaving.isEmpty {
            let parents = model.absentParents(of: leaving).map { PlainTextWriter.name(of: $0) }
            let targets = parents.isEmpty ? "" : ", to \(list(parents.sorted()))"
            notes.append("Foreign keys that lead to tables outside this scope: \(leaving.count)\(targets).")
        }
        let referring = referringTables(to: chosen, graph: graph)
        if !referring.isEmpty { notes.append("Tables outside this scope that refer to these: \(list(referring)).") }
        if case .schema(let name) = scope, let everything = try? objects(ofSchema: name, in: stored) {
            let views = everything.count { $0.kind == "view" }
            if views > 0 { notes.append("Not drawn: \(count(views, "view")).") }
        }
        let pending = model.tables.filter { $0.state == .loading }.map { PlainTextWriter.name(of: $0.ref) }
        if !pending.isEmpty {
            notes.append("Tables whose columns were not read yet: \(list(pending)). Open the connection in BerryDB to read them.")
        }
        let ruleless = model.tables.filter { $0.state == .loaded && $0.uniqueKeys == nil }
        let withoutRules = ruleless.map { PlainTextWriter.name(of: $0.ref) }
        if !withoutRules.isEmpty {
            notes.append(
                "Tables whose unique constraints, delete rules and update rules were not read: \(list(withoutRules)). "
                    + "A one-to-one relationship of theirs can be drawn as one-to-many."
            )
        }
        // The text says nothing of such a key, which is also what it says of
        // one without an action.
        let named = Set(ruleless.map(\.id))
        let unsettled = model.relationships.filter { !named.contains($0.child) }.compactMap { unknownActions(of: $0.constraint) }
        if !unsettled.isEmpty {
            notes.append(
                "What these foreign keys do is not known, which does not mean that they do nothing: \(list(unsettled.sorted())). "
                    + "The server did not tell this account, or the key is newer than the rules that were read."
            )
        }
        if !read.hasWholeKeys {
            notes.append(
                "Some foreign keys were stored without a name by an earlier version, so a key over several columns can be drawn as one relationship for each column."
            )
        }
        for loss in losses {
            let names = list(loss.subjects.map { PlainTextWriter.name($0) })
            switch loss.kind {
            case .tablesWithoutColumns:
                notes.append("DBML has no table without columns, so these are only named in a comment: \(names). Ask for detail all.")
            case .keysInComments: notes.append("DBML cannot hold these foreign keys, so they are in comments: \(names).")
            case .uniqueKeys: notes.append("Mermaid does not show unique keys over several columns: \(names).")
            case .actions:
                notes.append("Mermaid does not show what these foreign keys do on delete or on update: \(names). Ask for dbml or text.")
            default: break
            }
        }
        return notes
    }

    /// `shop.orders (customer_id) on delete and on update`, or nil for a key
    /// whose actions are known.
    private static func unknownActions(of key: ForeignKeyConstraint) -> String? {
        let events = [key.onDelete == nil ? "on delete" : nil, key.onUpdate == nil ? "on update" : nil].compactMap { $0 }
        guard !events.isEmpty else { return nil }
        let columns = key.pairs.map { PlainTextWriter.name($0.column) }.joined(separator: ", ")
        return "\(PlainTextWriter.name(of: key.source)) (\(columns)) \(events.joined(separator: " and "))"
    }

    /// Those with a foreign key to one of `chosen` that are not among them.
    private static func referringTables(to chosen: [SchemaObjectKey], graph: SchemaGraph) -> [String] {
        let shown = Set(chosen)
        var referring: Set<SchemaObjectKey> = []
        for object in chosen {
            let id = GraphID.node(object.kind == "view" ? .view : .table, database: object.database, name: object.name)
            for other in graph.neighbors(of: id, direction: .incoming, kinds: [.references]) {
                if let source = graph.nodes[other].map(key), !shown.contains(source) { referring.insert(source) }
            }
        }
        return referring.map { PlainTextWriter.name(of: TableRef(database: $0.database, name: $0.name)) }.sorted()
    }

    private static func count(_ number: Int, _ word: String) -> String { "\(number) \(word)" + (number == 1 ? "" : "s") }

    private static func list(_ names: [String]) -> String {
        let listed = names.prefix(maximumNotedNames).joined(separator: ", ")
        return names.count > maximumNotedNames ? "\(listed) and \(names.count - maximumNotedNames) more" : listed
    }
}
