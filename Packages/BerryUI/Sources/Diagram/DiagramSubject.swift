import BerryDriverKit

/// What a diagram was opened from.
enum DiagramSubject: Hashable, Sendable {
    case table(SchemaObject)
    /// Every table of a schema, or of the database where `schema` is nil, as
    /// on SQLite. `name` is what a person knows it by.
    case schema(String?, name: String, catalog: String?)

    var name: String {
        switch self {
        case .table(let table): table.name
        case .schema(_, let name, _): name
        }
    }

    /// The database that its tables are read from, on a server where one
    /// connection can change to another.
    var catalog: String? {
        switch self {
        case .table(let table): table.catalog
        case .schema(_, _, let catalog): catalog
        }
    }
}
