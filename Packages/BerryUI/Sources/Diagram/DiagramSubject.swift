import BerryDriverKit

/// What a diagram was opened from.
enum DiagramSubject: Hashable, Sendable {
    case table(SchemaObject)
    /// Every table of a schema, or of the database where `schema` is nil, as
    /// on SQLite. `name` is what a person knows it by.
    case schema(String?, name: String, catalog: String?)
    /// Some tables of a schema that has too many for one diagram.
    case group([TableRef], name: String, schema: String?, catalog: String?)

    var name: String {
        switch self {
        case .table(let table): table.name
        case .schema(_, let name, _), .group(_, let name, _, _): name
        }
    }

    var isGroup: Bool { if case .group = self { true } else { false } }

    /// The database that its tables are read from, on a server where one
    /// connection can change to another.
    var catalog: String? {
        switch self {
        case .table(let table): table.catalog
        case .schema(_, _, let catalog), .group(_, _, _, let catalog): catalog
        }
    }
}
