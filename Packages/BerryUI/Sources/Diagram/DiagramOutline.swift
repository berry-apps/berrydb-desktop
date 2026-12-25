import BerryDiagram
import BerryDriverKit
import Foundation

/// A line of the list beside a diagram.
enum DiagramOutlineItem: Hashable, Identifiable, Sendable {
    case table(DiagramNodeID)
    case column(String, of: DiagramNodeID)
    /// A key stands under both of its tables.
    case key(String, of: DiagramNodeID)
    /// A table of the schema that is not on the diagram.
    case absent(TableRef)

    var id: Self { self }

    init(_ match: DiagramSearch.Match) {
        self = match.column.map { .column($0, of: match.table) } ?? .table(match.table)
    }

    var table: DiagramNodeID {
        switch self {
        case .table(let id), .column(_, let id), .key(_, let id): id
        case .absent(let table): DiagramNodeID(table)
        }
    }
}

/// What the list beside a diagram is made of: its tables by name, and those
/// of the same schemas that it does not show.
struct DiagramOutline: Sendable {
    let model: DiagramModel
    let tables: [DiagramTable]
    let absent: [TableRef]
    private let byID: [DiagramNodeID: DiagramTable]
    private let keys: [DiagramNodeID: [DiagramRelationship]]
    private let search: DiagramSearch
    private let absentSearch: DiagramSearch

    /// - Parameter objects: what the sidebar lists.
    init(_ model: DiagramModel, besides objects: [SchemaObject], catalog: String?) {
        self.model = model
        // The card that counts the tables left out stands for none.
        let tables = model.tables.filter { $0.id != DiagramDrawing.omittedCard }
            .map { (order: $0.ref.name.naturalOrder, table: $0) }
            .sorted { ($0.order, $0.table.id.rawValue) < ($1.order, $1.table.id.rawValue) }.map(\.table)
        self.tables = tables
        byID = Dictionary(tables.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var keys: [DiagramNodeID: [DiagramRelationship]] = [:]
        for key in model.relationships {
            for table in Set([key.child, key.parent]) { keys[table, default: []].append(key) }
        }
        self.keys = keys
        let schemas = Set(tables.map(\.ref.database))
        let others = objects.filter { $0.kind == .table && $0.catalog == catalog && schemas.contains($0.database) }
        absent = DiagramModelBuilder.tables(others.map { DiagramModelBuilder.ref(of: $0) }, besides: tables.map(\.ref))
        search = DiagramSearch(tables)
        absentSearch = DiagramSearch(absent)
    }

    func table(_ id: DiagramNodeID) -> DiagramTable? { byID[id] }
    func keys(of table: DiagramNodeID) -> [DiagramRelationship] { keys[table] ?? [] }

    /// Every table, and below those in `expanded` their columns and keys.
    func items(expanded: Set<DiagramNodeID>) -> [DiagramOutlineItem] {
        tables.flatMap { table -> [DiagramOutlineItem] in
            guard expanded.contains(table.id) else { return [.table(table.id)] }
            let columns: [DiagramOutlineItem] = table.columns.map { .column($0.name, of: table.id) }
            return [.table(table.id)] + columns + keys(of: table.id).map { .key($0.id, of: table.id) }
        }
    }

    struct Found: Sendable, Equatable {
        var matches: [DiagramSearch.Match] = []
        /// How many there are, beyond those listed too.
        var total = 0
        var absent: [TableRef] = []
        var absentTotal = 0
    }

    /// The most names of each kind that are listed. Nobody reads more, and
    /// the next letter leaves fewer.
    static let listLimit = 500

    /// - Throws: `CancellationError`.
    func find(_ typed: String) throws -> Found {
        let (matches, total) = try search.matches(for: typed, limit: Self.listLimit)
        let (others, otherTotal) = try absentSearch.matches(for: typed, limit: Self.listLimit)
        let refs = Dictionary(absent.map { (DiagramNodeID($0), $0) }, uniquingKeysWith: { first, _ in first })
        return Found(matches: matches, total: total, absent: others.compactMap { refs[$0.table] }, absentTotal: otherTotal)
    }
}
