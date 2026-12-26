import Foundation

/// The field a collection is read in the order of.
public struct DocumentSort: Equatable, Sendable {
    public let field: String
    public let ascending: Bool

    public init(field: String, ascending: Bool) {
        self.field = field
        self.ascending = ascending
    }
}

/// Some of the documents of a collection that match `filter`, in the order of
/// `sort`. The `_id` decides between equal values and is the order without a
/// `sort`, so that the pages of an unchanged collection hold each document
/// once.
public struct DocumentPageRequest: Sendable {
    public let collection: String
    public let filter: BerryDocument
    public let sort: DocumentSort?
    /// How many documents the pages before this one held.
    public let skip: Int
    public let size: Int
    /// Goes to the server with the read, which can be found there by it.
    public let tag: String

    public init(
        collection: String, filter: BerryDocument = .object([]), sort: DocumentSort? = nil, skip: Int = 0, size: Int,
        tag: String = UUID().uuidString
    ) {
        self.collection = collection
        self.filter = filter
        self.sort = sort
        self.skip = skip
        self.size = size
        self.tag = tag
    }
}

/// A connection that reads a collection page by page, in an order that can be
/// chosen. Found with `as? any DocumentPaging`. Elasticsearch and Qdrant hand
/// out a token for the next page instead, see `DataSourceStats`.
public protocol DocumentPaging: Actor {
    /// The statistics at the end have a `nextPageToken` when there are more
    /// documents.
    nonisolated func page(_ request: DocumentPageRequest) -> AsyncThrowingStream<DataSourceEvent, Error>
    /// How many documents the server believes the collection has. It does not
    /// count them, so the number can be off. Nil when it takes long to tell.
    func estimatedCount(of collection: String) async -> Int64?
    /// Whether the collection compares texts in another way than byte by byte
    /// unless a request asks for that. False only when the server says that
    /// it does not.
    func hasOwnCollation(_ collection: String) async -> Bool
}

/// A store whose searches do not see the latest writes and can leave out
/// parts of a document, and which reads one by its id as it is now.
public protocol DocumentLookup: Actor {
    /// The whole document, with its vectors, or an error when the store does
    /// not hand them out. Nil when there is no document with this id. `id` is
    /// the one of a change set. What is returned also has the version that
    /// `DocumentEdit.command(on:)` asks for.
    func document(_ id: BerryDocument, in collection: String) async throws -> BerryDocument?
    /// The documents with these ids, in their order, to compare with those of
    /// a page: like there, a part can be left out. Each has its version, and
    /// nil stands for one that is not there.
    func documents(_ ids: [BerryDocument], in collection: String) async throws -> [BerryDocument?]
}
