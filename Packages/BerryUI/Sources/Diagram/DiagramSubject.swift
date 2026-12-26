import BerryDriverKit
import Foundation

/// What a diagram was opened from.
enum DiagramSubject: Hashable, Sendable {
    case table(SchemaObject)
    /// Every table of a schema, or of the database where `schema` is nil, as
    /// on SQLite. `name` is what a person knows it by.
    case schema(String?, name: String, catalog: String?)
    /// Some tables of a schema that has too many for one diagram.
    case group([TableRef], name: String, schema: String?, catalog: String?)
    /// The tables of a diagram that is kept under a name.
    case saved(UUID, [TableRef], name: String, catalog: String?)

    var name: String {
        switch self {
        case .table(let table): table.name
        case .schema(_, let name, _), .group(_, let name, _, _), .saved(_, _, let name, _): name
        }
    }

    /// Whether it is of some tables that were chosen.
    var isGroup: Bool {
        switch self {
        case .group, .saved: true
        case .table, .schema: false
        }
    }

    /// The database that its tables are read from, on a server where one
    /// connection can change to another.
    var catalog: String? {
        switch self {
        case .table(let table): table.catalog
        case .schema(_, _, let catalog), .group(_, _, _, let catalog), .saved(_, _, _, let catalog): catalog
        }
    }
}
