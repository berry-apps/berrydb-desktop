import BerryCore
import BerryDriverKit
import Foundation

/// The structure of a database and what its server counts, of one reading that
/// is not stored. `FindingsReport.once` makes a report from it.
public struct LiveReading: Sendable {
    public let snapshot: SchemaSnapshot
    public let statistics: StatsReading

    public init(snapshot: SchemaSnapshot, statistics: StatsReading) {
        self.snapshot = snapshot
        self.statistics = statistics
    }

    /// Reads both on a connection of its own, as `SessionCatalog.reading` does.
    ///
    /// Each part has a scope of its own. One around all of it would hold the
    /// locks of PostgreSQL until the end, and `StatsHarvester` leaves out the
    /// last values of the sequences for that reason, without which nothing
    /// tells how near a key is to its limit.
    ///
    /// - Parameter schemas: nil for all.
    /// - Throws: `CancellationError` when it was stopped, also while the
    ///   statistics are read, and what `SessionCatalog.reading` and
    ///   `SchemaSnapshotReader.read` throw. What the server refuses of the
    ///   statistics is a gap in them.
    public static func read(
        _ session: Session, schemas: [String]? = nil, progress: @escaping @Sendable (SchemaSnapshotReader.Progress) -> Void = { _ in }
    ) async throws -> LiveReading {
        try await read(session, schemas: schemas, most: nil, progress: progress)
    }

    /// - Parameter most: with more tables and views than this in several
    ///   schemas, of which none was chosen, it throws
    ///   `SchemaSnapshotReader.TooMany` and reads nothing but their list. Nil
    ///   for no such limit.
    package static func read(
        _ session: Session, schemas: [String]?, most: Int?, progress: @escaping @Sendable (SchemaSnapshotReader.Progress) -> Void
    ) async throws -> LiveReading {
        // The rows need an owner, and nothing stores them.
        let owner = session.profileID ?? session.id, driver = session.config.driver
        return try await SessionCatalog.reading(session, inOneScope: false) { catalog async throws -> LiveReading in
            let snapshot = try await SchemaSnapshotReader(catalog).read(schemas: schemas, most: most, progress: progress)
            let statistics = await StatsHarvester.harvest(
                profileID: owner, connection: catalog.connection, driver: driver,
                scope: schemas.map(SchemaScope.schemas) ?? .allUserSchemas, now: Date()
            )
            // It throws nothing, and what it was stopped at would look like
            // something that the server refused.
            try Task.checkCancellation()
            return LiveReading(snapshot: snapshot, statistics: statistics)
        }
    }
}
