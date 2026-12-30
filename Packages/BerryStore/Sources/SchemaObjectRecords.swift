import Foundation
import GRDB

/// One version of a table or view. It is valid from `firstSeen` until
/// `removedAt`; a row with no `removedAt` is the current version. A new row is
/// written only when `definitionHash` changes, and `previousID` links it to the
/// version it replaces.
///
/// `database` is nil for an engine with no namespace and is stored as `''`.
/// SQLite treats NULLs as distinct in a UNIQUE index
/// (https://www.sqlite.org/lang_createindex.html#unique_indexes), so a NULL
/// namespace would let the partial unique index admit a second current row.
/// Raw SQL must therefore filter `database = ''`, never `IS NULL`, for an
/// object without a namespace.
public struct SchemaObjectRecord: Codable, FetchableRecord, MutablePersistableRecord, Sendable, Identifiable {
    public static let databaseTableName = "schema_object"

    public var id: Int64?
    public var profileID: UUID
    public var database: String? {
        get { SchemaNamespace.read(storedDatabase) }
        set { storedDatabase = SchemaNamespace.stored(newValue) }
    }
    private var storedDatabase: String
    public var name: String
    /// `"table"` or `"view"`.
    public var kind: String
    public var fingerprint: String?
    public var definitionHash: String?
    /// The columns and indexes as canonical JSON. Nil while the object's
    /// detail has not been fetched yet. The store keeps it compressed; a
    /// fetched record holds the text, decompressed once when it is read.
    public var definition: String? {
        get { storedDefinition?.text }
        set { storedDefinition = newValue.map(StoredDefinition.init(text:)) }
    }
    private var storedDefinition: StoredDefinition?
    /// The column names, folded and newline-separated, which a column search
    /// matches against; empty while the definition is pending.
    public var columnText: String
    /// The index names, folded and newline-separated, which an index search
    /// matches against; empty while the definition is pending.
    public var indexText: String
    /// The name case-folded, which a name search compares whole, kept in step
    /// with `name` on every insert.
    private var searchName: String
    public var firstSeen: Date
    public var removedAt: Date?
    public var previousID: Int64?
    public var changeID: Int64?
    public var removedByChangeID: Int64?
    /// Whether this object's name has not been embedded yet. A row the listing
    /// inserts has it set; a new version of the object inherits it from the row
    /// it replaces, with `embeddingAttempts` back at 0; completing a pending
    /// row in place leaves it alone, because a detail does not change the name;
    /// and closing a row clears it, so only a current row is ever queued. Rows
    /// copied from the per-node graph start with it unset.
    public var needsEmbedding: Bool
    public var embeddingAttempts: Int

    public init(
        id: Int64? = nil, profileID: UUID, database: String?, name: String, kind: String,
        fingerprint: String? = nil, definitionHash: String? = nil, definition: String? = nil,
        columnText: String = "", indexText: String = "", firstSeen: Date, removedAt: Date? = nil, previousID: Int64? = nil,
        changeID: Int64? = nil, removedByChangeID: Int64? = nil,
        needsEmbedding: Bool = false, embeddingAttempts: Int = 0
    ) {
        self.id = id
        self.profileID = profileID
        self.storedDatabase = SchemaNamespace.stored(database)
        self.name = name
        self.kind = kind
        self.fingerprint = fingerprint
        self.definitionHash = definitionHash
        self.storedDefinition = definition.map(StoredDefinition.init(text:))
        self.columnText = columnText
        self.indexText = indexText
        self.searchName = SchemaSearchText.fold(name)
        self.firstSeen = firstSeen
        self.removedAt = removedAt
        self.previousID = previousID
        self.changeID = changeID
        self.removedByChangeID = removedByChangeID
        self.needsEmbedding = needsEmbedding
        self.embeddingAttempts = embeddingAttempts
    }

    private enum CodingKeys: String, CodingKey {
        case id, profileID, storedDatabase = "database", name, kind, fingerprint, definitionHash
        case storedDefinition = "definition"
        case columnText, indexText, searchName, firstSeen, removedAt, previousID, changeID, removedByChangeID
        case needsEmbedding, embeddingAttempts
    }

    public mutating func willInsert(_ db: Database) throws {
        searchName = SchemaSearchText.fold(name)
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

/// The form names are searched in: case-folded with Foundation's
/// `folding(options: .caseInsensitive, locale: nil)`, whose nil locale is
/// Foundation's system locale rather than the user's. The stored search
/// text and name and every search needle are folded alike, so a name
/// matches whatever case either is written in. Verified with Swift 6.3.3 on
/// macOS 26: it folds "ß" to "ss", both sigmas to one, "ﬁ" to "fi", the
/// micro sign and capital mu to mu and a long s to "s", which lower-casing
/// does not, leaves a line break as it is, and applies no Turkish rule to a
/// dotted capital I. The search tests pin those pairs in both directions.
public enum SchemaSearchText {
    public static func fold(_ text: String) -> String {
        text.folding(options: .caseInsensitive, locale: nil)
    }

    /// `names` folded and newline-separated: the column or index text of
    /// one object.
    public static func joined(_ names: [String]) -> String {
        fold(names.joined(separator: "\n"))
    }
}

/// A name waiting for its embedding, with the id of the version its vector
/// is stored through.
public struct SchemaEmbeddingQueueEntry: Sendable, Equatable {
    public let id: Int64
    public let name: String

    public init(id: Int64, name: String) {
        self.id = id
        self.name = name
    }
}

/// Which folded names of a definition a search matches against.
public enum SchemaSearchField: Sendable {
    case columns, indexes
}

/// A current object whose column or index names hold a search needle: its
/// version's id, for reading the definition, and its place in the listing's
/// order.
public struct SchemaSearchKey: Sendable, Equatable {
    public let id: Int64
    public let database: String?
    public let name: String
    /// `"table"` or `"view"`.
    public let kind: String

    public init(id: Int64, database: String?, name: String, kind: String) {
        self.id = id
        self.database = database
        self.name = name
        self.kind = kind
    }
}

/// A definition in the form the store keeps it: the canonical JSON
/// compressed with LZFSE in a BLOB. A 20-column definition of about 2 KB took
/// a 4 KB page to itself as text; compressed, several rows share a page.
/// LZFSE was chosen by measurement with Apple's Compression framework on
/// macOS 26, on a 2,017-byte definition: 433 bytes and 1.7 microseconds to
/// decompress, against 322 bytes and 13 microseconds for zlib and 518 bytes
/// for LZ4. A page of objects decompresses each of its rows, so the faster
/// read was worth the 111 bytes.
///
/// Text, which is written when compression fails, reads back as it is. A
/// blob that does not decompress reads back as text that is not a
/// definition. Every reader treats that as a definition not yet read, so
/// one damaged row fails no read of the connection and its object is listed
/// as pending. The store does not repair it: the row still counts as read,
/// so a listing does not ask for the object's detail again, and a detail
/// write with an unchanged hash refreshes only the fingerprint. The damage
/// stays until the object's definition changes and a new version replaces
/// the row. Checking each stored definition on every detail write would cost
/// a decompression per object per pass for an engine without fingerprints.
struct StoredDefinition: DatabaseValueConvertible, Codable, Sendable, Hashable {
    let text: String

    init(text: String) {
        self.text = text
    }

    // Codable lets a record that holds one synthesize its own conformance. A
    // record persists and fetches it through `DatabaseValueConvertible`:
    // GRDB 7.11.1's record coding prefers that conformance over Codable for
    // any property that has it, in GRDB/Record/EncodableRecord+Encodable.swift
    // and GRDB/Record/FetchableRecord+Decodable.swift
    // (https://github.com/groue/GRDB.swift/tree/v7.11.1/GRDB/Record), and a
    // store test reads the column back as a blob after a record insert.
    // Outside the store, Codable gives the text.

    init(from decoder: Decoder) throws {
        text = try decoder.singleValueContainer().decode(String.self)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(text)
    }

    // NSData's compression methods return autoreleased objects, and no
    // autorelease pool drains on the threads the store reads and writes on:
    // without a pool around each call, every definition read or written
    // stayed alive, and paging a hundred pages of changes kept 117 MB in a
    // release build (measured with malloc_zone_statistics).

    /// The text when compression fails, which the reader accepts as well.
    var databaseValue: DatabaseValue {
        autoreleasepool {
            guard let compressed = try? (Data(text.utf8) as NSData).compressed(using: .lzfse) else {
                return text.databaseValue
            }
            return (compressed as Data).databaseValue
        }
    }

    static func fromDatabaseValue(_ dbValue: DatabaseValue) -> StoredDefinition? {
        switch dbValue.storage {
        case let .blob(data):
            return autoreleasepool {
                guard let text = try? (data as NSData).decompressed(using: .lzfse) as Data else {
                    return StoredDefinition(text: String(decoding: data, as: UTF8.self))
                }
                return StoredDefinition(text: String(decoding: text, as: UTF8.self))
            }
        case let .string(text):
            return StoredDefinition(text: text)
        case .null, .int64, .double:
            return nil
        }
    }
}

/// A table or view, whichever version of it: two of one name in different
/// schemas, or a table and a view of one name, are different objects.
public struct SchemaObjectKey: Sendable, Hashable {
    public let database: String?
    public let name: String
    /// `"table"` or `"view"`, as the history records it.
    public let kind: String

    public init(database: String?, name: String, kind: String) {
        self.database = database
        self.name = name
        self.kind = kind
    }
}

/// Where an entry of a change's object side sits: the object, the version,
/// and whether the change introduced that version or closed it. Entries are
/// ordered by namespace, name, kind and version id, an introduced version
/// before a closed one of the same id.
public struct SchemaObjectChangePosition: Sendable, Hashable {
    public let database: String?
    public let name: String
    /// `"table"` or `"view"`.
    public let kind: String
    public let id: Int64
    public let introduced: Bool

    public init(database: String?, name: String, kind: String, id: Int64, introduced: Bool) {
        self.database = database
        self.name = name
        self.kind = kind
        self.id = id
        self.introduced = introduced
    }
}

/// One entry of a change's object side, without the version's definition:
/// a version the change introduced, or one it closed without introducing
/// the version that replaced it.
public struct SchemaObjectChangeEntry: Sendable, Equatable {
    public let position: SchemaObjectChangePosition
    /// The version this one replaced, or nil for an object first seen here.
    public let previousID: Int64?
}

/// Where an entry of a change's relation side sits: the relation's ends, its
/// row, and whether the change added or closed it. Entries are ordered by
/// source, target and row id, an added relation before a closed one of the
/// same id.
public struct SchemaRelationChangePosition: Sendable, Hashable {
    public let ends: SchemaRelationEnds
    public let id: Int64
    public let introduced: Bool

    public init(ends: SchemaRelationEnds, id: Int64, introduced: Bool) {
        self.ends = ends
        self.id = id
        self.introduced = introduced
    }
}

/// A foreign key from one column to another, valid from `firstSeen` until
/// `removedAt`.
///
/// `srcDatabase` and `dstDatabase` are nil for an engine with no namespace and
/// are stored as `''`. SQLite treats NULLs as distinct in a UNIQUE index
/// (https://www.sqlite.org/lang_createindex.html#unique_indexes), so a NULL
/// namespace would let the partial unique index admit a second current row.
/// Raw SQL must therefore filter `srcDatabase = ''` or `dstDatabase = ''`,
/// never `IS NULL`, for an endpoint without a namespace.
public struct SchemaRelationRecord: Codable, FetchableRecord, MutablePersistableRecord, Sendable, Identifiable {
    public static let databaseTableName = "schema_relation"

    public var id: Int64?
    public var profileID: UUID
    public var srcDatabase: String? {
        get { SchemaNamespace.read(storedSrcDatabase) }
        set { storedSrcDatabase = SchemaNamespace.stored(newValue) }
    }
    private var storedSrcDatabase: String
    public var srcName: String
    public var srcColumn: String
    public var dstDatabase: String? {
        get { SchemaNamespace.read(storedDstDatabase) }
        set { storedDstDatabase = SchemaNamespace.stored(newValue) }
    }
    private var storedDstDatabase: String
    public var dstName: String
    public var dstColumn: String
    public var constraintName: String?
    /// The foreign key this column pair belongs to: rows of one source table
    /// with the same value form one key. Written by the harvest as a hash of
    /// the key's target and pairs, so renaming a constraint does not make
    /// another key of it. A row of an earlier version holds `name:` and the
    /// constraint name, or nothing for an unnamed key, which then counts as
    /// a key of its own, until a pass has read the key again.
    public var keyID: String
    /// The pair's place in its key, from 0.
    public var position: Int
    public var firstSeen: Date
    public var removedAt: Date?
    public var changeID: Int64?
    public var removedByChangeID: Int64?

    public init(
        id: Int64? = nil, profileID: UUID,
        srcDatabase: String?, srcName: String, srcColumn: String,
        dstDatabase: String?, dstName: String, dstColumn: String,
        constraintName: String? = nil, keyID: String = "", position: Int = 0, firstSeen: Date, removedAt: Date? = nil,
        changeID: Int64? = nil, removedByChangeID: Int64? = nil
    ) {
        self.id = id
        self.profileID = profileID
        self.storedSrcDatabase = SchemaNamespace.stored(srcDatabase)
        self.srcName = srcName
        self.srcColumn = srcColumn
        self.storedDstDatabase = SchemaNamespace.stored(dstDatabase)
        self.dstName = dstName
        self.dstColumn = dstColumn
        self.constraintName = constraintName
        self.keyID = keyID
        self.position = position
        self.firstSeen = firstSeen
        self.removedAt = removedAt
        self.changeID = changeID
        self.removedByChangeID = removedByChangeID
    }

    private enum CodingKeys: String, CodingKey {
        case id, profileID, storedSrcDatabase = "srcDatabase", srcName, srcColumn
        case storedDstDatabase = "dstDatabase", dstName, dstColumn
        case constraintName, keyID, position, firstSeen, removedAt, changeID, removedByChangeID
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

/// The two column ends of a foreign key, without its dates or ids.
public struct SchemaRelationEnds: Sendable, Hashable {
    public let srcDatabase: String?
    public let srcName: String
    public let srcColumn: String
    public let dstDatabase: String?
    public let dstName: String
    public let dstColumn: String

    public init(
        srcDatabase: String?, srcName: String, srcColumn: String, dstDatabase: String?, dstName: String, dstColumn: String
    ) {
        self.srcDatabase = srcDatabase
        self.srcName = srcName
        self.srcColumn = srcColumn
        self.dstDatabase = dstDatabase
        self.dstName = dstName
        self.dstColumn = dstColumn
    }
}

/// One column pair of a foreign key and its place in it: what a graph of
/// the tables needs from each relation.
public struct SchemaKeyPair: Sendable, Hashable {
    public let ends: SchemaRelationEnds
    /// See `SchemaRelationRecord.keyID`.
    public let keyID: String
    public let position: Int

    public init(ends: SchemaRelationEnds, keyID: String, position: Int) {
        self.ends = ends
        self.keyID = keyID
        self.position = position
    }
}

extension SchemaRelationRecord {
    public var keyPair: SchemaKeyPair {
        SchemaKeyPair(
            ends: SchemaRelationEnds(
                srcDatabase: srcDatabase, srcName: srcName, srcColumn: srcColumn,
                dstDatabase: dstDatabase, dstName: dstName, dstColumn: dstColumn
            ),
            keyID: keyID, position: position
        )
    }
}

/// The tables and views one view reads. The namespace of each is nil where
/// the engine has none.
public struct SchemaViewSources: Sendable, Hashable {
    public struct Name: Sendable, Hashable {
        public let database: String?
        public let name: String

        public init(database: String?, name: String) {
            self.database = database
            self.name = name
        }
    }

    public let view: Name
    public let sources: [Name]

    public init(view: Name, sources: [Name]) {
        self.view = view
        self.sources = sources
    }
}

/// One object's statistics as plain values, without its update time: what a
/// summary of many tables reads, at a fraction of the cost of decoding each
/// row as a `SchemaStatsRecord`.
public struct SchemaStatsValues: Sendable, Equatable {
    public let database: String?
    public let name: String
    public let rows: Int64?
    public let sizeBytes: Int64?
    public let seqScan: Int64?
    public let idxScan: Int64?
    /// JSON object of per-index counters, as `SchemaStatsRecord.indexStats`.
    public let indexStats: String?
    /// As `SchemaTableHealth.sizeReadAt`.
    public let sizeReadAt: Int64?

    public init(
        database: String?, name: String, rows: Int64?, sizeBytes: Int64?, seqScan: Int64?, idxScan: Int64?, indexStats: String?,
        sizeReadAt: Int64? = nil
    ) {
        self.database = database
        self.name = name
        self.rows = rows
        self.sizeBytes = sizeBytes
        self.seqScan = seqScan
        self.idxScan = idxScan
        self.indexStats = indexStats
        self.sizeReadAt = sizeReadAt
    }
}

/// Live statistics for one object, overwritten in place on every pass.
///
/// `database` is nil for an engine with no namespace and is stored as `''`.
/// SQLite accepts NULL in a composite PRIMARY KEY
/// (https://www.sqlite.org/lang_createtable.html#the_primary_key) and never
/// matches it, so with a NULL namespace `save` would insert a second row
/// instead of overwriting the first. Raw SQL must filter `database = ''`,
/// never `IS NULL`, for an object without a namespace.
public struct SchemaStatsRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "schema_stats"

    public var profileID: UUID
    public var database: String? {
        get { SchemaNamespace.read(storedDatabase) }
        set { storedDatabase = SchemaNamespace.stored(newValue) }
    }
    private var storedDatabase: String
    public var name: String
    public var rows: Int64?
    public var sizeBytes: Int64?
    public var seqScan: Int64?
    public var idxScan: Int64?
    /// JSON object of `SchemaIndexCounters` by index name.
    public var indexStats: String?
    public var updatedAt: Date
    /// Since when the server has counted, in whole seconds. Nil when it does
    /// not say.
    public var countsSince: Date?
    /// Decoded each time it is read, because most readers of the statistics do
    /// not need it: take it once for each table. Nil also for a text of a later
    /// version that this one cannot read, so that it does not make the other
    /// numbers unreadable.
    public var health: SchemaTableHealth? {
        get { storedHealth.flatMap { try? JSONDecoder().decode(SchemaTableHealth.self, from: Data($0.utf8)) } }
        set { storedHealth = Self.healthText(newValue) }
    }
    private var storedHealth: String?

    public init(
        profileID: UUID, database: String?, name: String,
        rows: Int64? = nil, sizeBytes: Int64? = nil, seqScan: Int64? = nil, idxScan: Int64? = nil,
        indexStats: String? = nil, updatedAt: Date, countsSince: Date? = nil, health: SchemaTableHealth? = nil
    ) {
        self.profileID = profileID
        self.storedDatabase = SchemaNamespace.stored(database)
        self.name = name
        self.rows = rows
        self.sizeBytes = sizeBytes
        self.seqScan = seqScan
        self.idxScan = idxScan
        self.indexStats = indexStats
        self.updatedAt = updatedAt
        self.countsSince = countsSince
        self.storedHealth = Self.healthText(health)
    }

    /// Texts and whole numbers alone, which always encode.
    private static func healthText(_ health: SchemaTableHealth?) -> String? {
        guard let health else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(health)).map { String(decoding: $0, as: UTF8.self) }
    }

    private enum CodingKeys: String, CodingKey {
        case profileID, storedDatabase = "database", name, rows, sizeBytes, seqScan, idxScan, indexStats, updatedAt
        case countsSince, storedHealth = "healthJSON"
    }
}

/// The counters of one index in `SchemaStatsRecord.indexStats`.
public struct SchemaIndexCounters: Codable, Sendable, Equatable {
    public let idxScan: Int64
    /// Since when the server has counted, in seconds since 1970. Nil when it
    /// does not say.
    public let countsSince: Int64?
    /// What the server knows the index by. An index that is made again under
    /// the same name has another one. 0 when the server gives an index nothing
    /// but its name: what is said then holds for the name.
    public let oid: Int64?
    /// False while the server counts no scans, so that `idxScan` is an old
    /// number. Nil otherwise.
    public let isCounted: Bool?
    /// True when somebody reset the counters at `countsSince`. Nil when they
    /// began then for another reason, such as the first start of the server
    /// or a crash.
    public let wasReset: Bool?
    /// True when the server was a standby. Nil otherwise.
    public let isOnStandby: Bool?
    /// The last scan, in seconds since 1970. Nil when the server does not say.
    public let lastScan: Int64?
    /// True when the counters can have been cleared after `countsSince`, which
    /// is then only the start of the server. Nil otherwise.
    public let isStartLoose: Bool?

    public init(
        idxScan: Int64, countsSince: Int64? = nil, oid: Int64? = nil, isCounted: Bool? = nil, wasReset: Bool? = nil,
        isOnStandby: Bool? = nil, lastScan: Int64? = nil, isStartLoose: Bool? = nil
    ) {
        self.idxScan = idxScan
        self.countsSince = countsSince
        self.oid = oid
        self.isCounted = isCounted
        self.wasReset = wasReset
        self.isOnStandby = isOnStandby
        self.lastScan = lastScan
        self.isStartLoose = isStartLoose
    }

    /// Whether the counting period that began at `start`, in seconds since
    /// 1970, is the one of these counters. The start of a MySQL server is its
    /// clock less `Uptime`, which is in whole seconds
    /// (https://dev.mysql.com/doc/refman/8.4/en/server-status-variables.html#statvar_Uptime),
    /// so it moves by a second between two readings. A server that was started
    /// again has a start that is later by at least the time it ran.
    public func isOfPeriod(from start: Int64) -> Bool {
        guard let countsSince else { return false }
        return isStartLoose == true ? abs(countsSince - start) <= 5 : countsSince == start
    }
}

/// How far the counter behind a key has come.
public struct SchemaKeyUse: Codable, Sendable, Equatable {
    /// Why the last number is not known.
    public enum Unknown: String, Codable, Sendable {
        case neverUsed, noRight, onStandby
    }

    public let column: String
    public let type: String
    /// Nil when it is not known.
    public let last: Decimal?
    /// Where the counter begins and where it ends. One that counts down has
    /// the lower number as `limit`.
    public let first, limit: Decimal
    /// True only when the counter itself ends at `limit` and then starts again.
    /// A `bigint` sequence with CYCLE behind an `integer` column does not: the
    /// column is full first, and the insert fails.
    public let isCycling: Bool
    /// Why `last` is not known. Nil beside a `last` of nil when a later version
    /// of the app stored a reason that this one does not have.
    public let unknown: Unknown?
    /// Whether the server looked the counter up for this reading, where it can
    /// otherwise answer with a number that it keeps.
    public let isLookedUp: Bool

    /// How much of the way from `first` to `limit` is used, from 0 to 1. A
    /// counter can stand outside of it: one that was set back, or a sequence
    /// that goes on past the numbers its column can hold.
    public var share: Double? {
        guard let last else { return nil }
        guard limit != first else { return 1 }
        return min(max(NSDecimalNumber(decimal: (last - first) / (limit - first)).doubleValue, 0), 1)
    }

    public init(
        column: String, type: String, last: Decimal? = nil, first: Decimal, limit: Decimal, isCycling: Bool, unknown: Unknown? = nil,
        isLookedUp: Bool = false
    ) {
        self.column = column
        self.type = type
        self.last = last
        self.first = first
        self.limit = limit
        self.isCycling = isCycling
        self.unknown = unknown
        self.isLookedUp = isLookedUp
    }

    private enum CodingKeys: String, CodingKey {
        case column, type, last, first, limit, isCycling, unknown, isLookedUp
    }

    // The numbers are texts in JSON. `JSONEncoder` writes a `Decimal` as a
    // number, which a reader may take for a `Double`, and the limit of
    // BIGINT UNSIGNED does not fit one.

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func number(_ key: CodingKeys) throws -> Decimal {
            let text = try values.decode(String.self, forKey: key)
            guard let number = Decimal(string: text, locale: Self.numberLocale) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: values, debugDescription: "Not a number")
            }
            return number
        }
        column = try values.decode(String.self, forKey: .column)
        type = try values.decode(String.self, forKey: .type)
        last = try values.contains(.last) ? number(.last) : nil
        first = try number(.first)
        limit = try number(.limit)
        isCycling = try values.decode(Bool.self, forKey: .isCycling)
        // A reason of a later version costs neither the key nor the other
        // numbers of its table.
        unknown = try values.decodeIfPresent(String.self, forKey: .unknown).flatMap(Unknown.init(rawValue:))
        isLookedUp = try values.decodeIfPresent(Bool.self, forKey: .isLookedUp) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        func text(_ number: Decimal) -> String { number.description }
        try values.encode(column, forKey: .column)
        try values.encode(type, forKey: .type)
        try values.encodeIfPresent(last.map(text), forKey: .last)
        try values.encode(text(first), forKey: .first)
        try values.encode(text(limit), forKey: .limit)
        try values.encode(isCycling, forKey: .isCycling)
        try values.encodeIfPresent(unknown, forKey: .unknown)
        if isLookedUp { try values.encode(true, forKey: .isLookedUp) }
    }

    private static let numberLocale = Locale(identifier: "en_US_POSIX")
}

/// What the server says about the keys of a table and its upkeep. A number
/// that was not known is nil. A date is nil for two reasons, since PostgreSQL
/// has none also for what has not happened since its counters began
/// (https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-ALL-TABLES-VIEW):
/// - `lastVacuum` was read when `deadRows` is there, and `lastAnalyze` when
///   `changedSinceAnalyze` is. Nil then means that there was none.
/// - `lastRead` of nil means that nothing read the table only when
///   `SchemaStatsRecord.seqScan` and `idxScan` say 0 as well. Otherwise the
///   server does not keep that date.
///
/// `deadRows` and `changedSinceAnalyze` begin with 0 whenever the counters do
/// (`SchemaStatsRecord.countsSince`), which a crash causes too, whatever the
/// table holds. A VACUUM or an ANALYZE after that sets the first anew, and an
/// ANALYZE the second. Before that a low number says nothing.
public struct SchemaTableHealth: Codable, Sendable, Equatable {
    /// Nil when they were not read, empty when the server counts none.
    public var keys: [SchemaKeyUse]?
    public var deadRows, changedSinceAnalyze, transactionAge: Int64?
    /// Seconds since 1970.
    public var lastVacuum, lastAnalyze, lastRead: Int64?
    /// When `SchemaStatsRecord.rows` and `sizeBytes` were read, in seconds
    /// since 1970, where the last reading was refused them and they are of an
    /// earlier one. Nil when they are of the last.
    public var sizeReadAt: Int64?
    /// True for a partition of a PostgreSQL table that has the size of all its
    /// partitions in a row of its own. Nil otherwise.
    public var isPartition: Bool?

    public init(
        keys: [SchemaKeyUse]? = nil, deadRows: Int64? = nil, changedSinceAnalyze: Int64? = nil, transactionAge: Int64? = nil,
        lastVacuum: Int64? = nil, lastAnalyze: Int64? = nil, lastRead: Int64? = nil, sizeReadAt: Int64? = nil,
        isPartition: Bool? = nil
    ) {
        self.keys = keys
        self.deadRows = deadRows
        self.changedSinceAnalyze = changedSinceAnalyze
        self.transactionAge = transactionAge
        self.lastVacuum = lastVacuum
        self.lastAnalyze = lastAnalyze
        self.lastRead = lastRead
        self.sizeReadAt = sizeReadAt
        self.isPartition = isPartition
    }
}

/// One pass that changed the schema, with how many objects and relations it
/// added, changed and removed.
public struct SchemaChangeRecord: Codable, FetchableRecord, MutablePersistableRecord, Sendable, Identifiable {
    public static let databaseTableName = "schema_change"

    public var id: Int64?
    public var profileID: UUID
    public var at: Date
    public var added: Int
    public var changed: Int
    public var removed: Int
    public var relationsAdded: Int
    public var relationsRemoved: Int
    /// Tables and views of which nothing else is counted here and whose rules
    /// changed. A new version of a table counts as `changed`, and a foreign
    /// key that is only added or removed as a relation.
    public var rulesChanged: Int
    /// Functions, procedures and triggers, each version once. They are read
    /// after the tables.
    public var routinesAdded: Int
    public var routinesChanged: Int
    public var routinesRemoved: Int
    /// Why routines can have been missing from the list that found them added
    /// or removed, or else from the list before it, as text of the reader. Nil
    /// when none can: only then were `routinesRemoved` removed on the server
    /// and not just taken out of the sight of the account.
    public var routineListGaps: String?
    /// How many things of the tables and views changed: objects and foreign
    /// keys, each once. A change without any can have some in `routineCount`.
    public var itemCount: Int { added + changed + removed + relationsAdded + relationsRemoved + rulesChanged }
    public var routineCount: Int { routinesAdded + routinesChanged + routinesRemoved }
    /// The start of the last whole reading before the one at `at`, and the
    /// end of that one. The first is nil in a change that an earlier version
    /// recorded, and in one that holds routines alone.
    public var previousCheckAt: Date?
    public var finishedAt: Date?
    /// Where the connection led, as `ConnectionProfile.placeFingerprint(database:)`
    /// has it. Tables that only an earlier place has count as removed here. Nil
    /// in a change that an earlier version recorded.
    public var place: String?
    /// Whether what it lists as added, changed or removed can be what this
    /// place and the one that the connection led to before have in different
    /// ways. Kept with the change, since the routines of a place can be read
    /// long after its tables, and the changes before this one can be deleted.
    public var isAfterMove: Bool

    public init(
        id: Int64? = nil, profileID: UUID, at: Date,
        added: Int, changed: Int, removed: Int, relationsAdded: Int, relationsRemoved: Int, rulesChanged: Int = 0,
        routinesAdded: Int = 0, routinesChanged: Int = 0, routinesRemoved: Int = 0, routineListGaps: String? = nil,
        previousCheckAt: Date? = nil, finishedAt: Date? = nil, place: String? = nil, isAfterMove: Bool = false
    ) {
        self.id = id
        self.profileID = profileID
        self.at = at
        self.added = added
        self.changed = changed
        self.removed = removed
        self.relationsAdded = relationsAdded
        self.relationsRemoved = relationsRemoved
        self.rulesChanged = rulesChanged
        self.routinesAdded = routinesAdded
        self.routinesChanged = routinesChanged
        self.routinesRemoved = routinesRemoved
        self.routineListGaps = routineListGaps
        self.previousCheckAt = previousCheckAt
        self.finishedAt = finishedAt
        self.place = place
        self.isAfterMove = isAfterMove
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

/// Per-profile harvest state: what the last pass saw, and why the next one is
/// delayed or needs the user's attention.
public struct SchemaGraphStateRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "schema_graph_state"

    public var profileID: UUID
    public var versionToken: String?
    public var lastCheckedAt: Date?
    public var lastChangedAt: Date?
    /// JSON array of schema names, or nil for the driver's default scope.
    public var selectedSchemas: String?
    public var objectCount: Int
    public var detailedCount: Int
    public var lastErrorCode: String?
    public var lastErrorAt: Date?
    public var retryAfter: Date?
    /// `"selectSchemas"` when the catalog is too large to harvest whole, else nil.
    public var hint: String?
    /// Moves with every committed write that changes the stored objects,
    /// definitions or relations, whether or not the pass that wrote it
    /// completed, so a cache of the stored graph can key on it.
    public var revision: Int
    /// When rules were read for the first time: no change of them before it
    /// is recorded.
    public var rulesFrom: Date?
    /// The start of the last reading of rules that came to its end.
    public var rulesCheckedAt: Date?
    /// Since when the query history of the profile lacks nothing that was
    /// logged; nil when nothing was ever missing.
    public var historyFrom: Date?
    /// Since when the versions of routines are kept without a hole: the first
    /// list, or the end of the last version that was deleted for its age.
    public var routinesFrom: Date?
    /// The start of the last reading that listed all routines. Nil while no
    /// list was whole: which routines are new is not known then.
    public var routinesCheckedAt: Date?
    /// The start of the last reading that also asked for every text. See
    /// `BerryStore.recordFullRoutineReading(profileID:startedAt:)`.
    public var routinesReadInFullAt: Date?
    /// Why routines can be missing from the last list, as text of the reader.
    /// Nil when none can.
    public var routineListGaps: String?
    /// `ConnectionProfile.placeFingerprint(database:)` of the last list.
    public var routinesPlace: String?
    /// The same of the last list that was whole.
    public var routinesListedPlace: String?
    /// `selectedSchemas` at the last list that was whole, without the schemas
    /// that were taken out of the scope since: their routines are deleted.
    public var routinesScope: String?
    /// JSON array of the schemas that this list left out. Without a choice
    /// these are the other databases of a MySQL server, as a connection to one
    /// of them reads that one alone.
    public var routinesLeftOut: String?

    public init(profileID: UUID) {
        self.profileID = profileID
        objectCount = 0
        detailedCount = 0
        revision = 0
    }
}

extension SchemaGraphStateRecord {
    /// Whether the last whole list of routines was for every schema that is
    /// read now. False before the first one.
    package var hasListedRoutinesOfScope: Bool {
        routinesCheckedAt != nil && RoutineListScope(self).covers(selectedSchemas.map(RoutineListScope.names))
    }

    /// `routinesLeftOut` as names.
    package var schemasWithoutRoutineList: [String] { routinesLeftOut.map(RoutineListScope.names) ?? [] }
}

/// Which schemas the last whole list of routines was for. Of any other schema
/// it is not known which routines were there before.
struct RoutineListScope {
    /// Nil for the default scope of the driver.
    private let chosen: Set<String>?
    private let leftOut: Set<String>

    init(_ state: SchemaGraphStateRecord) {
        chosen = state.routinesScope.map { Set(Self.names($0)) }
        leftOut = Set(state.schemasWithoutRoutineList)
    }

    /// A trigger of the whole database has no schema and is in every list.
    func has(_ schema: String?) -> Bool {
        guard let schema else { return true }
        return !leftOut.contains(schema) && chosen?.contains(schema) != false
    }

    fileprivate func covers(_ selected: [String]?) -> Bool {
        guard let selected else { return chosen == nil }
        return selected.allSatisfy(has)
    }

    /// None for a text that cannot be read, so that the list is read again.
    fileprivate static func names(_ json: String) -> [String] { (try? JSONDecoder().decode([String].self, from: Data(json.utf8))) ?? [] }
}

/// One object as a catalog listing reports it, before its columns are read.
public struct SchemaListedObject: Sendable, Hashable {
    public let database: String?
    public let name: String
    /// `"table"` or `"view"`.
    public let kind: String
    /// A cheap token that changes whenever the object's structure may have
    /// changed, or nil when the engine has none.
    public let fingerprint: String?

    public init(database: String?, name: String, kind: String, fingerprint: String?) {
        self.database = database
        self.name = name
        self.kind = kind
        self.fingerprint = fingerprint
    }
}

/// One foreign-key column pair as a catalog listing reports it. The
/// constraint name is not part of the relation's identity: the store keeps at
/// most one current relation per key, source and destination column.
public struct SchemaListedRelation: Sendable, Hashable {
    public let srcDatabase: String?
    public let srcName: String
    public let srcColumn: String
    public let dstDatabase: String?
    public let dstName: String
    public let dstColumn: String
    public let constraintName: String?
    /// See `SchemaRelationRecord.keyID`.
    public let keyID: String
    public let position: Int

    public init(
        srcDatabase: String?, srcName: String, srcColumn: String,
        dstDatabase: String?, dstName: String, dstColumn: String, constraintName: String?,
        keyID: String = "", position: Int = 0
    ) {
        self.srcDatabase = srcDatabase
        self.srcName = srcName
        self.srcColumn = srcColumn
        self.dstDatabase = dstDatabase
        self.dstName = dstName
        self.dstColumn = dstColumn
        self.constraintName = constraintName
        self.keyID = keyID
        self.position = position
    }
}

public struct SchemaListingOutcome: Sendable, Equatable {
    public let added: Int
    public let removed: Int
    public let relationsAdded: Int
    public let relationsRemoved: Int
    /// Whether relations of an earlier version learned which key they
    /// belong to, which changes what a reader sees and is no schema change.
    public let keysRecorded: Bool
    /// The change row the listing wrote, or nil when nothing changed.
    public let changeID: Int64?
    /// The listed objects whose columns must be read: new ones, ones still
    /// without a definition, and ones whose fingerprint moved or is unknown.
    public let detailNeeded: [SchemaListedObject]
}

public struct SchemaRelationOutcome: Sendable, Equatable {
    public let added: Int
    public let removed: Int
    /// The change row the added and closed relations are attributed to, or nil
    /// when none was passed in and no relation changed.
    public let changeID: Int64?
}

/// An object's columns and indexes as read from the catalog.
public struct SchemaDetailWrite: Sendable, Hashable {
    public let database: String?
    public let name: String
    public let kind: String
    public let fingerprint: String?
    public let definitionHash: String
    /// Canonical JSON of the columns and indexes.
    public let definition: String
    /// The column names and the index names a search looks through, as
    /// `SchemaSearchText.joined` writes them. They must already be folded: a
    /// search folds only its needle, so text kept in another case would never
    /// match.
    public let columnText: String
    public let indexText: String

    public init(
        database: String?, name: String, kind: String, fingerprint: String?,
        definitionHash: String, definition: String, columnText: String = "", indexText: String = ""
    ) {
        self.database = database
        self.name = name
        self.kind = kind
        self.fingerprint = fingerprint
        self.definitionHash = definitionHash
        self.definition = definition
        self.columnText = columnText
        self.indexText = indexText
    }
}

public struct SchemaDetailOutcome: Sendable, Equatable {
    /// Objects whose definition changed, each written as a new version.
    public let changed: Int
    /// Objects whose definition hash was equal, so only the fingerprint was refreshed.
    public let unchanged: Int
    /// Objects whose first definition was written into their existing row.
    public let completed: Int
    /// The change row the new versions are attributed to, or nil when none was
    /// passed in and no version was written.
    public let changeID: Int64?
}

/// The mapping between a namespace in the Swift API (nil: the engine has none)
/// and its stored form (`''`).
enum SchemaNamespace {
    static func stored(_ namespace: String?) -> String { namespace ?? "" }

    static func read(_ stored: String) -> String? { stored.isEmpty ? nil : stored }
}
