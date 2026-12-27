import Foundation

/// Why a search store does not run a query, where its own answer would not
/// tell or comes too late.
public enum QueryRefusal: Sendable, Equatable {
    case openSearchHasNoESQL(version: String?)
    case tooOldForESQL(version: String)
    /// The version has it, or is not known.
    case esqlNotOffered
    case indexHasSlash(String)
    /// A name that only a part of the server's own can have.
    case noIndexName(String)
    /// As `isOnePathPart` says.
    case noCollectionName(String)
    /// The id of a document that a server in between can take for a part of
    /// the path.
    case idReadsAsPath(String)
    case collectionHasNoVectors
    /// The server's description of the collection has no part for vectors.
    case collectionNotDescribed
    /// The vectors of the collection have names, and the query gives none.
    case vectorNotChosen([String])
    /// `known` is empty when the one vector of the collection has no name.
    case unknownVector(String, known: [String])
    /// The query is not written the way a vector of this kind is.
    case vectorOfOtherKind(VectorField.Kind)
    case vectorLength(expected: Int, actual: Int)
    case sparseVectorIsUneven
    case numberIsNoByte
    case numberTooLarge(type: String)
    /// The version is nil when the server does not tell it.
    case tooOldForVectorQuery(version: String?)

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
        case .noIndexName(let index):
            return String(
                localized: "No index can have the name \(index). Nothing was sent.",
                bundle: dataSourceKitModuleBundle
            )
        case .noCollectionName(let name):
            return String(
                localized: "BerryDB cannot ask for a collection named “\(name)”. An empty name, “.”, “..” and a name with a slash, a backslash or a control character would change the address of the request. Nothing was sent.",
                bundle: dataSourceKitModuleBundle
            )
        case .idReadsAsPath(let id):
            return String(
                localized: "A document with the id \(id) cannot be written: a proxy on the way could read the id as the path of something else, even of the whole index. Nothing was sent.",
                bundle: dataSourceKitModuleBundle
            )
        case .collectionHasNoVectors:
            return String(
                localized: "The points of this collection have no vectors, so there is nothing to compare. Nothing was sent.",
                bundle: dataSourceKitModuleBundle
            )
        case .collectionNotDescribed:
            return String(
                localized: "The server did not say which vectors this collection has, so the search could not be checked. Nothing was sent.",
                bundle: dataSourceKitModuleBundle
            )
        case .vectorNotChosen(let names):
            let list = names.joined(separator: ", ")
            return String(
                localized: "The vectors of this collection have names. Choose the one to search by, in JSON with \"using\": \(list). Nothing was sent.",
                bundle: dataSourceKitModuleBundle
            )
        case .unknownVector(let name, let known) where known.isEmpty:
            return String(
                localized: "This collection has no vector named \(name): its only vector has no name. Leave out \"using\". Nothing was sent.",
                bundle: dataSourceKitModuleBundle
            )
        case .unknownVector(let name, let known):
            let list = known.joined(separator: ", ")
            return String(
                localized: "This collection has no vector named \(name). It has: \(list). Nothing was sent.",
                bundle: dataSourceKitModuleBundle
            )
        case .vectorOfOtherKind(.dense):
            return String(
                localized: "This vector is a list of numbers. Write the query like [0.1, 0.2]. Nothing was sent.",
                bundle: dataSourceKitModuleBundle
            )
        case .vectorOfOtherKind(.sparse):
            return String(
                localized: "This vector is sparse. Write the query like {\"indices\": [1, 5], \"values\": [0.3, 0.8]}. Nothing was sent.",
                bundle: dataSourceKitModuleBundle
            )
        case .vectorOfOtherKind(.multi):
            return String(
                localized: "This vector is made of several lists. Write the query like [[0.1, 0.2], [0.3, 0.4]]. Nothing was sent.",
                bundle: dataSourceKitModuleBundle
            )
        case .vectorLength(let expected, let actual):
            return String(
                localized: "The collection takes \(expected) numbers for this vector, and the query has \(actual). Nothing was sent.",
                bundle: dataSourceKitModuleBundle
            )
        case .sparseVectorIsUneven:
            return String(
                localized: "A sparse vector needs one value for each index, and each index only once. Nothing was sent.",
                bundle: dataSourceKitModuleBundle
            )
        case .numberIsNoByte:
            return String(
                localized: "The collection stores this vector as uint8, which takes whole numbers from 0 to 255. Nothing was sent.",
                bundle: dataSourceKitModuleBundle
            )
        case .numberTooLarge(let type):
            return String(
                localized: "A number of the vector is too large for \(type). Nothing was sent.",
                bundle: dataSourceKitModuleBundle
            )
        case .tooOldForVectorQuery(version: nil):
            return String(
                localized: "A search by a named, sparse or multiple vector or by a similar point needs Qdrant 1.10 or later, and this server does not have it.",
                bundle: dataSourceKitModuleBundle
            )
        case .tooOldForVectorQuery(let version?):
            return String(
                localized: "A search by a named, sparse or multiple vector or by a similar point needs Qdrant 1.10 or later, and this server has \(version). Nothing was sent.",
                bundle: dataSourceKitModuleBundle
            )
        }
    }
}

extension QueryRefusal {
    /// Whether `name` is one part of the path of a request, and stays one
    /// when a server on the way resolves the dots and joins the slashes of a
    /// path (https://www.rfc-editor.org/rfc/rfc3986#section-6.2.2.3). With
    /// another name the request would be one for something else. The rule for
    /// every name that a driver puts into a path.
    public static func isOnePathPart(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != ".." else { return false }
        return !name.unicodeScalars.contains { scalar in
            scalar == "/" || scalar == "\\" || scalar.properties.generalCategory == .control
        }
    }
}

extension DataSourceError {
    public static func refused(_ refusal: QueryRefusal) -> DataSourceError { .queryFailed(refusal.message) }
}
