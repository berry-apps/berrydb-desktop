import Foundation

/// A collection/table-like grouping inside a `DataSourceDriver` (Mongo
/// collection, Qdrant collection) — the sibling of `SchemaObject`
/// (BerryDriverKit), scoped down to what schema-less stores actually have.
public struct CollectionRef: Sendable, Hashable, Identifiable {
    public let database: String?
    public let name: String
    public var id: String { "\(database ?? "").\(name)" }

    public init(database: String? = nil, name: String) {
        self.database = database
        self.name = name
    }
}

/// Query shapes native to each `DataSourceDriver` — no shared SQL-like
/// surface exists across document/vector stores, so this stays a closed
/// per-driver enum rather than a generic string.
public enum DataSourceQuery: Sendable {
    case mongoFind(collection: String, filter: BerryDocument, projection: BerryDocument?, limit: Int?)
    case mongoAggregate(collection: String, pipeline: [BerryDocument])
    /// `getIndexes()` — lists every index on the collection (always includes
    /// at least the default `_id_` index).
    case mongoListIndexes(collection: String)
    case qdrantSearch(collection: String, vector: VectorQuery, filter: BerryDocument?, topK: Int, scoreThreshold: Double?)
    /// With the vectors unless told otherwise, so that a copy of a collection
    /// never lacks them.
    case qdrantScroll(collection: String, filter: BerryDocument?, pageToken: String?, withVectors: Bool = true)
    /// Query DSL search, bounded by `from`/`size` — the ES analogue of
 /// `.qdrantSearch`'s bounded top-K. `query`
    /// `.null` (or an empty object) means "match everything", same
    /// empty-means-match-all convention as `.mongoFind`'s `filter`. A nil
    /// `size` is the driver's own. `parts` holds the other keys of the search
    /// body, such as `sort` and `aggs`, which are sent as they are.
    case esSearch(index: String, query: BerryDocument, from: Int, size: Int?, parts: BerryDocument = .null)
    /// Point-in-Time + `search_after` deep pagination — the ES analogue of
 /// `.qdrantScroll`'s offset-token paging: one
    /// page per call, `pageToken` opaquely carries the open PIT id plus the
    /// last hit's sort values forward.
    case esScroll(index: String, query: BerryDocument, pageToken: String?, withVectors: Bool = false)
}

/// Result stream event — mirrors `ResultEvent` (BerryDriverKit): batched
/// 500–1000 items, terminated by `.complete`.
public enum DataSourceEvent: Sendable {
    case items([BerryDocument])
    case complete(DataSourceStats)
}

public struct DataSourceStats: Sendable {
    public let itemsReturned: Int
    public let duration: Duration
    /// Opaque continuation for `.qdrantScroll`-style sequential paging —
    /// nil when the result set is exhausted.
    public let nextPageToken: String?
    /// Whether items match that a limit of the app's own left out. A limit
    /// written in the query is the person's choice and not told here, as with
    /// a `LIMIT` in SQL.
    public let isCutShort: Bool
    /// Why the server left out documents that belong to the answer.
    public let missing: MissingResults?
    /// What a search computed over the documents, as the JSON the server
    /// sent: a parsed document has neither the order of the keys nor every
    /// digit of a number.
    public let aggregations: String?

    /// Without `isCutShort`, a next page says that there is more.
    public init(
        itemsReturned: Int, duration: Duration, nextPageToken: String? = nil, isCutShort: Bool? = nil,
        missing: MissingResults? = nil, aggregations: String? = nil
    ) {
        self.itemsReturned = itemsReturned
        self.duration = duration
        self.nextPageToken = nextPageToken
        self.isCutShort = isCutShort ?? (nextPageToken != nil)
        self.missing = missing
        self.aggregations = aggregations
    }
}

/// Write request — the document/vector-store analogue of `ChangeSet`
/// (BerryCore): always previewed in the native command shape before being
/// applied (principle).
public enum DataSourceChangeSet: Sendable {
    case insert(collection: String, document: BerryDocument)
    /// Grid-driven edit: the row's exact `_id`/point-id is already known.
    /// `DocumentEdit` makes the patches of the document editor and says how
    /// one removes a field.
    case update(collection: String, id: BerryDocument, patch: BerryDocument)
    /// Grid-driven delete: the row's exact `_id`/point-id is already known.
    case delete(collection: String, id: BerryDocument)
    /// Shell-script-driven: `updateOne`/`updateMany` target by an arbitrary
    /// filter rather than a known id. `update` carries the full update
    /// document as written (e.g. `{ $set: {...}, $push: {...} }`), not just
    /// a patch — unlike `.update`, which the caller wraps in `$set` itself.
    /// `collation` says how the filter compares texts; nil leaves that to
    /// the collection.
    case updateByFilter(
        collection: String, filter: BerryDocument, update: BerryDocument, multi: Bool, collation: BerryDocument? = nil
    )
    /// Shell-script-driven: `deleteOne`/`deleteMany` target by an arbitrary
    /// filter rather than a known id.
    case deleteByFilter(collection: String, filter: BerryDocument, multi: Bool)
    /// `drop()`, which removes the whole collection. On production its
    /// confirmation asks for the collection's name.
    case dropCollection(collection: String)
    /// `createIndex(keys, options)`. A schema change: confirmed on
    /// production only.
    case createIndex(collection: String, keys: BerryDocument, options: BerryDocument?)
    /// `dropIndex(indexName)`. Classified as a drop, like SQL's DROP INDEX,
    /// so production asks for the index name.
    case dropIndex(collection: String, indexName: String)
    /// `renameCollection(newName)`. The driver always passes
    /// `dropTarget: false`, so a name collision fails instead of destroying
    /// the collection already there; that is why this is a schema change
    /// and not a drop.
    case renameCollection(collection: String, newName: String)

    /// Target collection name for this change set.
    public var collection: String {
        switch self {
        case .insert(let c, _),
             .update(let c, _, _),
             .delete(let c, _),
             .updateByFilter(let c, _, _, _, _),
             .deleteByFilter(let c, _, _),
             .dropCollection(let c),
             .createIndex(let c, _, _),
             .dropIndex(let c, _),
             .renameCollection(let c, _):
            return c
        }
    }
}

public struct DataSourceWriteResult: Sendable {
    public let affectedCount: Int
    public let insertedID: BerryDocument?

    public init(affectedCount: Int, insertedID: BerryDocument? = nil) {
        self.affectedCount = affectedCount
        self.insertedID = insertedID
    }
}
