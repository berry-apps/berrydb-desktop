import Foundation

/// Why a search store does not run a query, where its own answer would not
/// tell or comes too late.
public enum QueryRefusal: Sendable, Equatable {
    case openSearchHasNoESQL(version: String?)
    case tooOldForESQL(version: String)
    /// The version has it, or is not known.
    case esqlNotOffered
    case indexHasSlash(String)

    public var message: String {
        switch self {
        case .openSearchHasNoESQL(let version):
            let name = ["OpenSearch", version].compactMap(\.self).joined(separator: " ")
            return String(
                localized: "This server is \(name), which has no ES|QL. Write the search as JSON instead.",
                bundle: dataSourceKitModuleBundle
            )
        case .tooOldForESQL(let version):
            return String(
                localized: "ES|QL needs Elasticsearch 8.11 or later, and this server has \(version). Write the search as JSON instead.",
                bundle: dataSourceKitModuleBundle
            )
        case .esqlNotOffered:
            return String(
                localized: "This server does not offer ES|QL. An administrator can have switched it off (xpack.esql.enabled). Write the search as JSON instead.",
                bundle: dataSourceKitModuleBundle
            )
        case .indexHasSlash(let index):
            return String(
                localized: "The name of an index cannot have a slash: \(index). Nothing was sent.",
                bundle: dataSourceKitModuleBundle
            )
        }
    }
}

extension DataSourceError {
    public static func refused(_ refusal: QueryRefusal) -> DataSourceError { .queryFailed(refusal.message) }
}
