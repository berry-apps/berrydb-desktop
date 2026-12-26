import BerryCore
import BerryDriverKit
import Foundation

/// What an object tab asks the server. Tests answer in its place.
struct ObjectReader: Sendable {
    enum Access: Sendable, Equatable {
        /// Not on the connection of the person's statements while a
        /// transaction is open there.
        case apart
        /// On that connection, because somebody asked for it. It sees what
        /// the open transaction has changed.
        case inTransaction
    }

    /// Why a question was not sent.
    enum Refusal: Error, Equatable {
        /// There is no other connection than the one with the transaction.
        case transactionIsOpen
        /// The count would hold up the person's own statements.
        case countsOnlyWhenAsked
        /// Nobody asked for a count that takes this long.
        case countTookTooLong
        /// It waited behind a statement of the person, who ended the wait in
        /// the notice that the window shows meanwhile.
        case waitWasStopped
    }

    var detail: @Sendable (TableRef, Access) async throws -> TableDetail
    var foreignKeys: @Sendable (TableRef, Access) async throws -> [ForeignKeyConstraint]
    /// The last argument says whether somebody asked for the rows to be
    /// counted, on an engine that has no other number of them.
    var stats: @Sendable (TableRef, Access, Bool) async throws -> TableStats
    var definition: @Sendable (SchemaObject, Access) async throws -> String
    var isListed: @Sendable (SchemaObject, Access) async throws -> Bool
}

/// The connections that the object tabs of a workspace read on, apart from
/// the one of the person's statements. A read there neither waits for those
/// statements nor becomes part of their transaction, which an error of the
/// server could end.
///
/// Rows are counted on a connection of their own: SQLite reads a whole table
/// for that, and the columns of another table must not wait for it.
actor ObjectConnections {
    /// A count that nobody asked for ends after this. While SQLite reads a
    /// file that is not in write-ahead mode, a COMMIT of another connection
    /// waits (https://www.sqlite.org/lockingv3.html#writing), and this app's
    /// connections give up on it after three seconds.
    private let countLimit: Duration
    /// A connection that the server refused is asked for again after this.
    private static let retryAfter: Duration = .seconds(60)

    nonisolated let reads: MetadataConnections
    nonisolated let counts: MetadataConnections
    private nonisolated let reader: DiagramReader
    private nonisolated let counter: DiagramReader
    private var refused: [UUID: ContinuousClock.Instant] = [:]
    private var readCount = 0
    /// To be released once the last read has ended.
    private var unneeded: Session?
    private var releasing: Task<Void, Never>?

    init(
        reads: MetadataConnections = MetadataConnections(), counts: MetadataConnections = MetadataConnections(),
        countLimit: Duration = .seconds(1)
    ) {
        self.countLimit = countLimit
        self.reads = reads
        self.counts = counts
        reader = DiagramReader(connections: reads)
        counter = DiagramReader(connections: counts)
    }

    /// False where only the session's own connection can read: a database in
    /// memory, an engine without transactions, which needs no other one, and
    /// a server that takes no further connection.
    func canRead(_ session: Session) async throws -> Bool {
        guard session.supportsTransactions, !session.hasPrivateDatabase else { return false }
        if let last = refused[session.id], last.duration(to: .now) < Self.retryAfter { return false }
        await waitForRelease()
        do {
            _ = try await reads.connection(for: session, within: MetadataConnections.statementTimeout)
            refused[session.id] = nil
            return true
        } catch let error as CancellationError {
            throw error
        } catch {
            if Task.isCancelled { throw CancellationError() }
            refused[session.id] = .now
            return false
        }
    }

    func read<Value: Sendable>(
        for session: Session, in database: String?, _ body: @escaping @Sendable (any Introspector) async throws -> Value
    ) async throws -> Value {
        await begin()
        defer { end() }
        let reader = reader
        return try await Self.inWords { try await reader.read(for: session, database: database, body) }
    }

    /// Counts the rows of `table`, for as long as it takes when `isAsked`.
    func count(_ table: TableRef, for session: Session, isAsked: Bool) async throws -> TableStats {
        await begin()
        defer { end() }
        let counter = counter
        let limit: Duration = isAsked ? .seconds(24 * 60 * 60) : countLimit
        return try await Self.inWords {
            do {
                return try await counter.read(for: session, database: nil, within: limit) { try await $0.tableStats(table) }
            } catch DiagramReader.Failure.tookTooLong where !isAsked {
                throw ObjectReader.Refusal.countTookTooLong
            }
        }
    }

    /// Closes the connections of `session` once nothing reads on them, so
    /// that the server does not keep them for nothing. The next read opens
    /// others.
    func release(_ session: Session) {
        guard readCount == 0 else {
            unneeded = session
            return
        }
        guard releasing == nil else { return }
        let (reads, counts, id) = (reads, counts, session.id)
        releasing = Task {
            await reads.abandon(sessionID: id)
            await counts.abandon(sessionID: id)
            releasing = nil
        }
    }

    private func begin() async {
        await waitForRelease()
        unneeded = nil
        readCount += 1
    }

    private func end() {
        readCount -= 1
        guard readCount == 0, let session = unneeded else { return }
        unneeded = nil
        release(session)
    }

    /// A read that overtook the release would lose its connection.
    private func waitForRelease() async {
        while let task = releasing { await task.value }
    }

    /// No connection is opened for `sessionID` after this.
    nonisolated func close(sessionID: UUID) async {
        await reads.close(sessionID: sessionID)
        await counts.close(sessionID: sessionID)
    }

    nonisolated func closeAll() async {
        await reads.closeAll()
        await counts.closeAll()
    }

    /// The reader's own failures have no text for a person.
    private static func inWords<Value: Sendable>(_ read: @Sendable () async throws -> Value) async throws -> Value {
        do {
            return try await read()
        } catch let error as DiagramReader.Failure {
            throw DriverError.queryFailed(message: DiagramText.reason(for: error), code: nil)
        }
    }
}

extension ObjectReader {
    /// - Parameter isTransactionOpen: whether the person has a transaction
    ///   open on the connection of `session`.
    init(
        session: Session, catalog: SchemaCatalog, connections: ObjectConnections,
        isTransactionOpen: @escaping @MainActor @Sendable () -> Bool
    ) {
        let source = Source(session: session, catalog: catalog, connections: connections, isTransactionOpen: isTransactionOpen)
        self.init(
            detail: { table, access in
                try await source.read(in: table.catalog, access) {
                    try await $0.tableDetail(table)
                } shared: {
                    try await $0.tableDetail(table)
                }
            },
            foreignKeys: { table, access in
                // Only the read is bound to the catalog; no key names it.
                let named = TableRef(database: table.database, name: table.name)
                return try await source.read(in: table.catalog, access) {
                    try await $0.foreignKeyConstraints(.touching([named]))
                } shared: {
                    try await $0.foreignKeys(touching: table)
                }
            },
            stats: { table, access, isAsked in
                if ObjectText.countsRows(session.config.driver) { return try await source.count(table, access, isAsked: isAsked) }
                return try await source.read(in: table.catalog, access) {
                    try await $0.tableStats(table)
                } shared: {
                    try await $0.tableStats(table)
                }
            },
            definition: { object, access in
                try await source.read(in: object.catalog, access) {
                    try await $0.ddl(of: object)
                } shared: {
                    try await $0.ddl(of: object)
                }
            },
            isListed: { object, access in
                try await source.read(in: object.catalog, access) {
                    try await SchemaCatalog.isListed(object, by: $0)
                } shared: {
                    try await $0.isListed(object)
                }
            }
        )
    }

    /// Chooses the connection for each question.
    private struct Source: Sendable {
        let session: Session
        let catalog: SchemaCatalog
        let connections: ObjectConnections
        let isTransactionOpen: @MainActor @Sendable () -> Bool

        func read<Value: Sendable>(
            in database: String?, _ access: Access,
            apart: @escaping @Sendable (any Introspector) async throws -> Value,
            shared: @escaping @Sendable (SchemaCatalog) async throws -> Value
        ) async throws -> Value {
            if access == .apart, try await connections.canRead(session) {
                return try await connections.read(for: session, in: database, apart)
            }
            return try await readShared(access, shared)
        }

        func count(_ table: TableRef, _ access: Access, isAsked: Bool) async throws -> TableStats {
            if access == .apart, try await connections.canRead(session) {
                return try await connections.count(table, for: session, isAsked: isAsked)
            }
            guard isAsked else { throw Refusal.countsOnlyWhenAsked }
            let session = session
            return try await readShared(access) { catalog in
                // The scope has the connection to itself here, so the
                // interrupt cannot end a statement of the person. A request
                // to libSQL ends with its task.
                try await withTaskCancellationHandler {
                    try await catalog.tableStats(table)
                } onCancel: {
                    if session.config.driver == .sqlite { session.connection.cancelCurrentQuery() }
                }
            }
        }

        /// A transaction can still open after the look for one, so the read
        /// is always kept apart from it by a savepoint.
        private func readShared<Value: Sendable>(
            _ access: Access, _ body: @escaping @Sendable (SchemaCatalog) async throws -> Value
        ) async throws -> Value {
            if access == .apart, await isTransactionOpen() { throw Refusal.transactionIsOpen }
            let catalog = catalog
            do {
                return try await catalog.keepingTransaction { try await body(catalog) }
            } catch DriverError.cancelled {
                throw Refusal.waitWasStopped
            }
        }
    }
}
