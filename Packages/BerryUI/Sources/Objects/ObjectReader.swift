import BerryCore
import BerryDriverKit
import BerryGraph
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
        /// The count would run on the connection of the person's statements
        /// and hold them up.
        case countsOnlyWhenAsked
        /// Nobody asked for a count that takes this long.
        case countTookTooLong
        /// It waited behind a statement of the person, who ended the wait in
        /// the notice that the window shows meanwhile.
        case waitWasStopped
        /// It is asked only on a connection of BerryDB's own, and there is
        /// none.
        case noConnectionOfItsOwn
    }

    var detail: @Sendable (TableRef, Access) async throws -> TableDetail
    var foreignKeys: @Sendable (TableRef, Access) async throws -> [ForeignKeyConstraint]
    /// Nil when the server had nothing to tell.
    var rules: @Sendable (TableRef, Access) async throws -> TableRules? = { _, _ in nil }
    /// The rows are counted for it on an engine that has no other number of
    /// them, for a second at the most.
    var stats: @Sendable (TableRef, Access) async throws -> TableStats
    var definition: @Sendable (SchemaObject, Access) async throws -> String
    var isListed: @Sendable (SchemaObject, Access) async throws -> Bool
    /// What BerryDB recorded about a table. It is read from its own store, so
    /// no server is asked. Nil where nothing is said about it.
    var history: @Sendable (SchemaObject) async -> ObjectHistory? = { _ in nil }
    /// The numbers of rows that somebody had counted, from the same store. Nil
    /// where none are kept, or they could not be read.
    var counted: @Sendable (SchemaObject) async -> [Measurements.Kept]? = { _ in nil }
    /// What the server says of a function, procedure or trigger. Several where
    /// tables have triggers of one name, and none when it lists none.
    var routine: @Sendable (SchemaObject, Access) async throws -> [RoutineInfo] = { _, _ in [] }
    /// The functions, procedures and triggers that use a table or view, from
    /// BerryDB's own store. Nil where nothing is said about them.
    var routinesUsing: @Sendable (SchemaObject) async -> StoredRoutines<TableRoutines>? = { _ in nil }
    /// What the same store has about a function, procedure or trigger.
    var recorded: @Sendable (SchemaObject) async -> StoredRoutines<RecordedRoutine>? = { _ in nil }
    /// Where the columns of a view come from. No view is run for it. Nil on an
    /// engine for which that is not known.
    /// - Parameter isBehind: the page is that of another view, which reads
    ///   this one.
    var sources: @Sendable (_ view: SchemaObject, _ isBehind: Bool, Access) async throws -> ViewColumns? = { _, _, _ in nil }
    /// The listed tables and views of the database of an object, by references
    /// without a catalog.
    var listed: @Sendable (SchemaObject) async -> [TableRef: SchemaObjectKind] = { _ in [:] }
}

/// The connections that the object tabs of a workspace read on, apart from
/// the one of the person's statements. A read there neither waits for those
/// statements nor becomes part of their transaction, which an error of the
/// server could end.
actor ObjectConnections {
    /// A count that nobody asked for ends after this. While SQLite reads a
    /// file that is not in write-ahead mode, a COMMIT of another connection
    /// waits (https://www.sqlite.org/lockingv3.html#writing), and this app's
    /// connections give up on it after three seconds.
    private let countLimit: Duration
    /// A connection that the server refused is asked for again after this.
    private static let retryAfter: Duration = .seconds(60)
    /// A connection that was idle for this long is asked whether it still
    /// answers. A router or a firewall forgets an idle connection without a
    /// word, and so does a server while the Mac sleeps; the first read would
    /// then wait for its whole time limit.
    private let checkAfter: Duration
    private let checkLimit: Duration
    /// The most one read, or the opening of the connection for it, may take.
    private let readLimit: Duration

    nonisolated let reads: MetadataConnections
    private nonisolated let reader: DiagramReader
    private var refused: [UUID: ContinuousClock.Instant] = [:]
    private var readCount = 0
    /// When the last read ended, until something reads again.
    private var idleSince: ContinuousClock.Instant?
    /// To be released once the last read has ended.
    private var unneeded: Session?
    private var releasing: Task<Void, Never>?

    init(
        reads: MetadataConnections = MetadataConnections(), countLimit: Duration = .seconds(1),
        checkAfter: Duration = .seconds(60), checkLimit: Duration = .seconds(3),
        readLimit: Duration = MetadataConnections.statementTimeout
    ) {
        self.countLimit = countLimit
        self.checkAfter = checkAfter
        self.checkLimit = checkLimit
        self.readLimit = readLimit
        self.reads = reads
        reader = DiagramReader(connections: reads, limit: readLimit)
    }

    /// False where only the session's own connection can read: a database in
    /// memory, an engine without transactions, which needs no other one, and
    /// a server that takes no further connection.
    func canRead(_ session: Session) async throws -> Bool {
        guard session.supportsTransactions, !session.hasPrivateDatabase else { return false }
        if let last = refused[session.id], last.duration(to: .now) < Self.retryAfter { return false }
        await waitForRelease()
        do {
            let connection = try await reads.connection(for: session, within: readLimit)
            if await !stillAnswers(connection) {
                await reads.abandon(sessionID: session.id)
                _ = try await reads.connection(for: session, within: readLimit)
            }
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

    /// Asks only a connection that nothing reads on, since the question would
    /// wait for the read. The sleep of the Mac counts as idle time.
    private func stillAnswers(_ connection: any DriverConnection) async -> Bool {
        guard readCount == 0, let since = idleSince, since.duration(to: .now) >= checkAfter else { return true }
        // One caller asks.
        idleSince = nil
        do {
            return try await DiagramReader.answer(within: checkLimit) { await connection.ping() }
        } catch {
            // A caller that was cancelled has not learned anything.
            return error is CancellationError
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

    /// Counts the rows of `table`, for no longer than `countLimit`.
    func count(_ table: TableRef, for session: Session) async throws -> TableStats {
        await begin()
        defer { end() }
        let (reader, limit) = (reader, countLimit)
        return try await Self.inWords {
            do {
                return try await reader.read(for: session, database: nil, within: limit) { try await $0.tableStats(table) }
            } catch DiagramReader.Failure.tookTooLong {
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
        let (reads, id) = (reads, session.id)
        releasing = Task {
            await reads.abandon(sessionID: id)
            releasing = nil
        }
    }

    /// The connections of a session were lost, and others can be opened now.
    /// The next read opens one, also while an earlier one still waits, and a
    /// server that could not be reached before is asked again.
    func abandon(sessionID: UUID) async {
        refused[sessionID] = nil
        await reads.abandon(sessionID: sessionID)
    }

    private func begin() async {
        await waitForRelease()
        unneeded = nil
        idleSince = nil
        readCount += 1
    }

    private func end() {
        readCount -= 1
        if readCount == 0 { idleSince = .now }
        guard readCount == 0, let session = unneeded else { return }
        unneeded = nil
        release(session)
    }

    /// A read that overtook the release would lose its connection.
    private func waitForRelease() async {
        while let task = releasing { await task.value }
    }

    /// No connection is opened for `sessionID` after this.
    nonisolated func close(sessionID: UUID) async { await reads.close(sessionID: sessionID) }

    nonisolated func closeAll() async { await reads.closeAll() }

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
    /// - Parameters:
    ///   - names: the listed objects, which a name in the text of a routine or
    ///     the source of a view column can mean.
    ///   - isTransactionOpen: whether the person has a transaction open on the
    ///     connection of `session`.
    init(
        session: Session, catalog: SchemaCatalog, connections: ObjectConnections,
        names: @escaping @MainActor @Sendable () -> [SchemaObject] = { [] },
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
            rules: { table, access in
                try await source.read(in: table.catalog, access) {
                    try await SchemaCatalog.rules(of: table, by: $0)
                } shared: {
                    var rules = try await $0.rules(of: table)
                    // PostgreSQL writes the query of a view for the search
                    // path of the connection. The other connection reads with
                    // an empty one, as the schema history does; this query
                    // would differ from both without any change.
                    if session.config.driver == .postgres, rules?.viewText != nil {
                        let unknown = rules?.unknown ?? []
                        rules?.unknown = unknown + ["view_text"]
                        rules?.viewText = nil
                        rules?.viewRelease = nil
                    }
                    return rules
                }
            },
            stats: { table, access in
                if ObjectText.countsRows(session.config.driver) { return try await source.count(table, access) }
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
            },
            routine: { object, access in
                let driver = session.config.driver, database = object.catalog ?? session.config.database, names = await names()
                let read: @Sendable (any Introspector) async throws -> [RoutineInfo] = {
                    try await RoutineCatalog.routines(of: object, on: $0, driver: driver, database: database, among: names)
                }
                return try await source.read(in: object.catalog, access, apart: read) { try await $0.read(object.catalog, read) }
            },
            sources: { object, isBehind, access in
                // Only the read is bound to the catalog. The references have none.
                let view = TableRef(database: object.database, name: object.name)
                let read: @Sendable (any Introspector) async throws -> ViewColumns? = {
                    try await ($0 as? any ViewColumnReading)?.columns(ofView: view)
                }
                // MySQL and MariaDB prepare the text of the view for it, which
                // waits for the locks on its tables. The connection of the
                // person's statements waits as long as the server allows, a
                // year by default
                // (https://dev.mysql.com/doc/refman/8.4/en/server-system-variables.html#sysvar_lock_wait_timeout),
                // and the others give up after seconds. They see the same views
                // also while a transaction is open, since CREATE, ALTER and
                // DROP VIEW commit it
                // (https://dev.mysql.com/doc/refman/8.4/en/implicit-commit.html).
                if session.config.driver == .mysql { return try await source.readOnlyApart(in: object.catalog, read) }
                guard isBehind else {
                    return try await source.read(in: object.catalog, access, apart: read) { try await $0.read(object.catalog, read) }
                }
                // There can be many, which would hold up the person's
                // statements.
                guard access == .apart else { throw Refusal.transactionIsOpen }
                return try await source.readOnlyApart(in: object.catalog, read)
            },
            listed: { object in
                let listed = await names().filter { $0.kind.isRelational && $0.catalog == object.catalog }
                return Dictionary(
                    listed.map { (TableRef(database: $0.database, name: $0.name), $0.kind) }, uniquingKeysWith: { first, _ in first }
                )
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
            if access == .apart, let value = try await readApart({ try await connections.read(for: session, in: database, apart) }) {
                return value
            }
            return try await readShared(access, shared)
        }

        /// Never on the connection of the person's statements.
        func readOnlyApart<Value: Sendable>(
            in database: String?, _ body: @escaping @Sendable (any Introspector) async throws -> Value
        ) async throws -> Value {
            guard let value = try await readApart({ try await connections.read(for: session, in: database, body) })
            else { throw Refusal.noConnectionOfItsOwn }
            return value
        }

        /// Never on the connection of the person's statements.
        func count(_ table: TableRef, _ access: Access) async throws -> TableStats {
            guard access == .apart, let stats = try await readApart({ try await connections.count(table, for: session) })
            else { throw Refusal.countsOnlyWhenAsked }
            return stats
        }

        /// Nil where there is no other connection. One that the server closed
        /// while it was idle, or that broke, fails with the first read on it.
        /// That says nothing about the server, so another one is opened and
        /// asked once.
        private func readApart<Value: Sendable>(_ read: @Sendable () async throws -> Value) async throws -> Value? {
            guard try await connections.canRead(session) else { return nil }
            do {
                return try await read()
            } catch let error where QueryFailure(error).isConnectionLost {
                guard try await connections.canRead(session) else { return nil }
                return try await read()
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
