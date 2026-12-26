import Foundation

/// The id of a Qdrant point: a whole number of 64 bits without a sign, or a
/// UUID (https://qdrant.tech/documentation/manage-data/points/#point-ids).
public enum PointID: Sendable, Hashable {
    case number(UInt64)
    case uuid(String)

    /// Nil for text that is neither.
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Qdrant also reads a UUID without its hyphens.
        let isPlainUUID = trimmed.count == 32 && trimmed.allSatisfy(\.isHexDigit)
        if let number = UInt64(trimmed) {
            self = .number(number)
        } else if isPlainUUID || UUID(uuidString: trimmed) != nil {
            self = .uuid(trimmed)
        } else {
            return nil
        }
    }

    /// From a value that `JSONSerialization` read, where a boolean is a
    /// number with the type "c".
    public init?(jsonObject: Any) {
        if let text = jsonObject as? String {
            self.init(text)
            return
        }
        guard let number = jsonObject as? NSNumber, String(cString: number.objCType) != "c" else { return nil }
        guard let whole = number as? UInt64 else { return nil }
        self = .number(whole)
    }

    /// From the id in a document, where the upper half of the numbers is
    /// negative: `BerryDocument` has no whole number without a sign.
    public init?(_ document: BerryDocument) {
        switch document {
        case .int(let number): self = .number(UInt64(bitPattern: number))
        case .string(let text), .objectID(let text): self.init(text)
        default: return nil
        }
    }

    public var document: BerryDocument {
        switch self {
        case .number(let number): return .int(Int64(bitPattern: number))
        case .uuid(let text): return .string(text)
        }
    }

    public var text: String {
        switch self {
        case .number(let number): return String(number)
        case .uuid(let text): return text
        }
    }

    public var jsonObject: Any {
        switch self {
        case .number(let number): return number
        case .uuid(let text): return text
        }
    }
}

extension PointID {
    /// A point as JSON, where its id is the number that the server has.
    /// `BerryDocument.jsonObject` writes the upper half as negative numbers,
    /// which are the ids of no point.
    public static func jsonObject(ofPoint point: BerryDocument) -> Any {
        let json = point.jsonObject
        guard let id = point["id"].flatMap({ PointID($0) }), var object = json as? [String: Any] else { return json }
        object["id"] = id.jsonObject
        return object
    }

    /// The point that `object` says. `BerryDocument.init(jsonObject:)` makes
    /// a fraction of an id from the upper half. Nil when the id is none; a
    /// point does not need one before it is saved.
    public static func point(fromJSONObject object: [String: Any]) -> BerryDocument? {
        let point = BerryDocument(jsonObject: object)
        guard let value = object["id"], case .object(let fields) = point else { return point }
        guard let id = PointID(jsonObject: value) else { return nil }
        return .object(fields.map { name, value in (name, name == "id" ? id.document : value) })
    }
}

/// What a Qdrant search compares the points of a collection with.
public struct VectorQuery: Sendable, Equatable, ExpressibleByArrayLiteral {
    public enum Target: Sendable, Equatable {
        case dense([Float])
        case sparse(indices: [UInt32], values: [Float])
        case multi([[Float]])
        /// The vector of a point, which the answer leaves out
        /// (https://github.com/qdrant/qdrant/blob/v1.10.1/lib/collection/src/operations/universal_query/collection_query.rs#L285).
        case point(PointID)
    }

    public var target: Target
    /// The name of the vector that is compared; nil for the one without.
    public var using: String?
    /// Whether the points come with their vectors.
    public var loadsVectors: Bool

    public init(_ target: Target, using: String? = nil, loadsVectors: Bool = false) {
        self.target = target
        self.using = using
        self.loadsVectors = loadsVectors
    }

    public init(arrayLiteral elements: Float...) { self.init(.dense(elements)) }
}

/// A vector that the points of a collection can have.
public struct VectorField: Sendable, Hashable {
    public enum Kind: Sendable { case dense, sparse, multi }

    /// Nil for the vector of a collection that gives it no name.
    public let name: String?
    public let kind: Kind
    /// How many numbers it has; nil for a sparse one, which can have any.
    public let size: Int?
    /// The server's name for how two vectors are compared, e.g. "Cosine".
    public let distance: String?
    /// The server's name for the type of the numbers; nil for its usual one,
    /// float32.
    public let datatype: String?

    public init(name: String?, kind: Kind, size: Int? = nil, distance: String? = nil, datatype: String? = nil) {
        self.name = name
        self.kind = kind
        self.size = size
        self.distance = distance
        self.datatype = datatype
    }
}

extension VectorField {
    /// Whether a smaller score is a better one, which makes the threshold of
    /// a search the largest score
    /// (https://github.com/qdrant/qdrant/blob/v1.10.1/lib/segment/src/types.rs#L198).
    public var isNearestSmallest: Bool { distance == "Euclid" || distance == "Manhattan" }
}

/// A connection to a store of vectors.
public protocol VectorSearching: DataSourceConnection {
    func vectorFields(of collection: String) async throws -> [VectorField]
    /// The points with these ids that the collection has, in any order. A
    /// filter could not hold each of the ids: see `PointID.document`.
    func points(_ ids: [PointID], withVectors: Bool, in collection: String) async throws -> [BerryDocument]
}

extension VectorSearching {
    /// The point with all of its vectors; nil when the collection has none
    /// with this id.
    public func point(_ id: PointID, in collection: String) async throws -> BerryDocument? {
        try await points([id], withVectors: true, in: collection).first
    }
}

extension VectorQuery {
    /// Why a collection with `fields` cannot answer this; nil when it can.
    public func refusal(by fields: [VectorField]) -> QueryRefusal? {
        if fields.isEmpty { return .collectionHasNoVectors }
        guard let field = fields.first(where: { $0.name == using }) else {
            let known = fields.compactMap(\.name)
            if let using { return .unknownVector(using, known: known) }
            return .vectorNotChosen(known)
        }
        switch target {
        case .point:
            return nil
        case .dense(let numbers):
            if field.kind == .sparse { return .vectorOfOtherKind(.sparse) }
            return field.refusal(of: [numbers])
        case .multi(let rows):
            if field.kind != .multi { return .vectorOfOtherKind(field.kind) }
            return field.refusal(of: rows)
        case .sparse(let indices, let values):
            if field.kind != .sparse { return .vectorOfOtherKind(field.kind) }
            if indices.count != values.count || Set(indices).count != indices.count { return .sparseVectorIsUneven }
            return values.allSatisfy(\.isFinite) ? nil : .numberTooLarge(type: "float32")
        }
    }
}

extension VectorField {
    private static let largestFloat16: Float = 65_504

    /// `rows` is one row for a dense vector.
    fileprivate func refusal(of rows: [[Float]]) -> QueryRefusal? {
        if rows.isEmpty { return .vectorLength(expected: size ?? 1, actual: 0) }
        for row in rows {
            if let size, row.count != size { return .vectorLength(expected: size, actual: row.count) }
            // JSON has no text for these, and `JSONSerialization` raises an
            // exception that Swift cannot catch.
            if !row.allSatisfy(\.isFinite) { return .numberTooLarge(type: "float32") }
            // The server cuts such a number, 0.7 to 0, without a word
            // (https://github.com/qdrant/qdrant/blob/v1.10.1/lib/segment/src/data_types/primitive.rs#L124).
            if datatype == "uint8", !row.allSatisfy(Self.isByte) { return .numberIsNoByte }
            if datatype == "float16", row.contains(where: { abs($0) > Self.largestFloat16 }) {
                return .numberTooLarge(type: "float16")
            }
        }
        return nil
    }

    private static func isByte(_ number: Float) -> Bool {
        number >= 0 && number <= 255 && number == number.rounded()
    }
}
