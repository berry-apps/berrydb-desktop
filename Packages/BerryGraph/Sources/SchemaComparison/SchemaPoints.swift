import BerryDriverKit
import BerryStore
import Foundation

/// A schema that somebody named to compare with it later. Its copy is a schema
/// file, so it stays whole when the history around it is cleaned up.
public struct SchemaPoint: Identifiable, Equatable, Sendable {
    /// What the copy tells of, to say so without reading it.
    public struct Coverage: Codable, Equatable, Sendable {
        /// The database it is of, where that is known.
        public let database: String?
        /// Those that were read, or with `isWhole` those that held a table or
        /// view.
        public let schemas: [String]
        public let isWhole: Bool
        public let objects: Int
        /// The tables and views of which something could not be read then.
        public let unread: Int
        /// Whether the account certainly saw everything. Nil for an engine
        /// that lists also what an account has no right to.
        public let sawEverything: Bool?

        init(_ snapshot: SchemaSnapshot, database: String?) {
            self.database = snapshot.facts?.database ?? database
            schemas = (snapshot.limitedTo ?? snapshot.schemas).sorted()
            isWhole = snapshot.limitedTo == nil
            objects = snapshot.objects.count
            unread = snapshot.objects.filter { !$0.isReadWhole || !$0.isRecordedWhole }.count
            sawEverything = snapshot.engine.hidesObjectsWithoutRights ? snapshot.facts?.seesEverything == true : nil
        }
    }

    public let id: UUID
    public let profileID: UUID
    public let name: String
    public let note: String
    /// The time whose schema it is.
    public let takenAt: Date
    public let storedBytes: Int
    /// Nil when another version of the app wrote it in a way that this one
    /// cannot read.
    public let coverage: Coverage?

    init(_ record: SchemaPointRecord) {
        id = record.id
        profileID = record.profileID
        name = record.name
        note = record.note
        takenAt = record.takenAt
        storedBytes = record.storedBytes
        coverage = try? JSONDecoder().decode(Coverage.self, from: Data(record.coverageJSON.utf8))
    }
}

/// Keeps the named points of the connections. It opens no connection.
public struct SchemaPoints: Sendable {
    public enum Refusal: Error, Equatable {
        /// Nothing was read, so everything would differ from it.
        case empty
        /// The point was deleted in the meantime.
        case deleted
    }

    /// What the points of one connection may take in the store, in bytes. A
    /// schema of 1,000 tables takes about half a megabyte, and the largest
    /// that a schema file can hold about 5.
    public static let limit = 100_000_000

    private let store: BerryStore

    public init(store: BerryStore) { self.store = store }

    /// The latest first.
    public func all(of profileID: UUID) throws -> [SchemaPoint] {
        try store.schemaPoints(profileID: profileID).map { SchemaPoint($0) }
    }

    /// The schema that a pass at `date` found. Throws when a part of it is not
    /// stored any more.
    public func recorded(_ profileID: UUID, at date: Date) throws -> SchemaSnapshot {
        guard let driver = try store.driverID(ofProfile: profileID).flatMap(DriverID.init(rawValue:)) else {
            throw SchemaBaselines.Refusal.notSaved
        }
        return try RecordedSchemaReader(store: store).readWhole(profileID: profileID, driver: driver, at: date)
    }

    /// Keeps a copy of `snapshot` under a name. Throws `SchemaPointsFull` when
    /// there is no room for it.
    ///
    /// - Parameter database: what the connection calls its database, for an
    ///   engine that does not tell.
    @discardableResult
    public func add(
        _ snapshot: SchemaSnapshot, for profileID: UUID, name: String, note: String, database: String? = nil,
        limit: Int = SchemaPoints.limit
    ) throws -> SchemaPoint {
        guard !snapshot.objects.isEmpty else { throw Refusal.empty }
        let record = try store.addSchemaPoint(
            profileID: profileID, name: name, note: note, takenAt: snapshot.readAt,
            coverageJSON: try SchemaBaseline.json(SchemaPoint.Coverage(snapshot, database: database)),
            copy: String(decoding: try SchemaFile.data(of: snapshot), as: UTF8.self), limit: limit
        )
        return SchemaPoint(record)
    }

    public func change(_ id: UUID, name: String, note: String) throws {
        guard try store.updateSchemaPoint(id: id, name: name, note: note) else { throw Refusal.deleted }
    }

    public func delete(_ id: UUID) throws { try store.deleteSchemaPoint(id: id) }

    /// The schema of the point as one side of a comparison.
    public func schema(of id: UUID) throws -> SchemaSnapshot {
        guard let copy = try store.schemaPointCopy(id: id) else { throw Refusal.deleted }
        return SchemaBaselines.side(try SchemaFile.snapshot(from: Data(copy.utf8)))
    }
}
