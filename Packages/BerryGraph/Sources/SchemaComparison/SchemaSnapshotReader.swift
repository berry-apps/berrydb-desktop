import BerryCore
import BerryDriverKit
import BerryStore
import Foundation

/// Reads one side of a comparison from a server, with the queries of a
/// harvest and nothing else: no rows, no counts, no write.
public struct SchemaSnapshotReader: Sendable {
    public struct Progress: Sendable, Equatable {
        public let done: Int
        public let total: Int

        public init(done: Int, total: Int) {
            self.done = done
            self.total = total
        }
    }

    /// There are more tables and views than should be read without asking, and
    /// in more than one schema. Nothing but their names was read.
    package struct TooMany: Error, Equatable {
        package struct Schema: Sendable, Hashable, Identifiable {
            package let name: String
            /// Of its tables and views.
            package let count: Int

            package var id: String { name }

            package init(name: String, count: Int) {
                self.name = name
                self.count = count
            }
        }

        /// By name.
        package let schemas: [Schema]

        package init(schemas: [Schema]) { self.schemas = schemas }
    }

    /// Above this many tables and views a person chooses the schemas, as for
    /// the stored schema.
    package static let mostUnasked = HarvestPass.selectSchemasThreshold

    private let introspector: any TableRulesReading
    private let engine: SchemaSnapshot.Engine
    private let version: String
    private let chunkSize: Int
    private let readsListed: Bool

    /// - Parameter introspector: of a connection that nothing else uses. The
    ///   reads of one chunk share a transaction where the engine has one for
    ///   catalog reads.
    /// - Parameter readsListed: whether each object also gets its definition
    ///   as the schema history writes it, to be compared with the past or kept
    ///   in a file.
    public init(
        introspector: any TableRulesReading, engine: SchemaSnapshot.Engine, version: String, chunkSize: Int = 200, readsListed: Bool = false
    ) {
        self.introspector = introspector
        self.engine = engine
        self.version = version
        self.chunkSize = chunkSize
        self.readsListed = readsListed
    }

    package init(_ catalog: SessionCatalog, readsListed: Bool = false) {
        self.init(introspector: catalog.introspector, engine: catalog.engine, version: catalog.version, readsListed: readsListed)
    }

    /// The tables and views of `schemas`, or of all with nil. Throws when the
    /// list cannot be read, the connection is lost or the task is cancelled;
    /// what the server refuses after that is marked in the result.
    public func read(
        schemas: [String]?, now: @Sendable () -> Date = Date.init, progress: @Sendable (Progress) -> Void = { _ in }
    ) async throws -> SchemaSnapshot {
        try await read(schemas: schemas, most: nil, now: now, progress: progress)
    }

    /// - Parameter most: With more tables and views than this in several
    ///   schemas, of which none was chosen, it throws `TooMany` before it reads
    ///   any of them. Nil for no such limit.
    package func read(
        schemas: [String]?, most: Int?, now: @Sendable () -> Date = Date.init, progress: @Sendable (Progress) -> Void = { _ in }
    ) async throws -> SchemaSnapshot {
        let scope: SchemaScope = schemas.map(SchemaScope.schemas) ?? .allUserSchemas
        let readAt = now()
        let summaries = try await withCatalogReads(on: introspector) { try await introspector.objectSummaries(scope: scope) }
        let listed = engine == .sqlserver ? summaries.filter { !Self.isUnnamedHistory($0.ref.name) } : summaries
        if schemas == nil, let most, listed.count > most {
            let counts = Dictionary(listed.map { ($0.ref.database ?? "", 1) }, uniquingKeysWith: +)
            if counts.count > 1 {
                throw TooMany(schemas: counts.sorted { $0.key < $1.key }.map { TooMany.Schema(name: $0.key, count: $0.value) })
            }
        }
        let facts = try await self.facts(scope)
        progress(Progress(done: 0, total: listed.count))
        var objects: [SchemaSnapshot.Object] = []
        objects.reserveCapacity(listed.count)
        let looks = TableLooks()
        for start in stride(from: 0, to: listed.count, by: chunkSize) {
            try Task.checkCancellation()
            let chunk = Array(listed[start..<min(start + chunkSize, listed.count)])
            objects += try await read(chunk, looks)
            progress(Progress(done: objects.count, total: listed.count))
        }
        try Task.checkCancellation()
        let found = Set(summaries.compactMap(\.ref.database))
        var snapshot = SchemaSnapshot(
            engine: engine, version: version, readAt: readAt, schemas: schemas ?? found.sorted(), objects: objects, facts: facts
        )
        // There "all" means the database of the connection when it names one.
        snapshot.limitedTo = schemas ?? (engine.schemaIsDatabase ? facts?.database.map { [$0] } : nil)
        return snapshot
    }

    /// The tables and views that have the names of `keys`, whichever of both
    /// they are, or all with nil. One that is not there is not in the result.
    public func read(named keys: Set<SchemaObjectKey>?) async throws -> [SchemaSnapshot.Object] {
        let schemas = Set((keys ?? []).compactMap(\.database)).sorted()
        let scope: SchemaScope = schemas.isEmpty ? .allUserSchemas : .schemas(schemas)
        let names = keys.map { keys in Set(keys.map { [$0.database, $0.name] }) }
        let summaries = try await withCatalogReads(on: introspector) { try await introspector.objectSummaries(scope: scope) }
        let listed = summaries.filter { names?.contains([$0.ref.database, $0.ref.name]) ?? true }
        var objects: [SchemaSnapshot.Object] = []
        let looks = TableLooks()
        for start in stride(from: 0, to: listed.count, by: chunkSize) {
            try Task.checkCancellation()
            objects += try await read(Array(listed[start..<min(start + chunkSize, listed.count)]), looks)
        }
        return objects
    }

    /// The history table of a temporal table that was declared without a name
    /// for it. SQL Server puts the object id into the name, which differs in
    /// every database, and keeps its columns like those of the table
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/tables/creating-a-system-versioned-temporal-table).
    static func isUnnamedHistory(_ name: String) -> Bool {
        name.range(of: #"^MSSQL_TemporalHistoryFor_\d+(_[0-9A-Fa-f]+)?$"#, options: .regularExpression) != nil
    }

    /// Nil when the server refuses them, which the comparison then says.
    private func facts(_ scope: SchemaScope) async throws -> CatalogFacts? {
        guard let reading = introspector as? any CatalogFactsReading else { return nil }
        do {
            return try await withCatalogReads(on: introspector) { try await reading.catalogFacts(scope: scope) }
        } catch {
            try Task.checkCancellation()
            if Self.endsTheReading(error) { throw error }
            return nil
        }
    }

    private func read(_ chunk: [SchemaObjectSummary], _ looks: TableLooks) async throws -> [SchemaSnapshot.Object] {
        do {
            return try await describe(chunk, looks)
        } catch {
            try Task.checkCancellation()
            if Self.endsTheReading(error) { throw error }
            // One object without rights must not hide the others of its chunk.
            // After a time limit a reading one by one would only take longer.
            let isRefusal = (error as? DriverError)?.isRefusal ?? false
            guard isRefusal, chunk.count > 1 else { return chunk.map { Self.unread($0, error) } }
            var objects: [SchemaSnapshot.Object] = []
            for summary in chunk { objects += try await read([summary], looks) }
            return objects
        }
    }

    /// The rules come first. On PostgreSQL their read empties the search path
    /// of the transaction, and the defaults read after it then name the schema
    /// of a sequence or a type whatever the path of the account is.
    private func describe(_ chunk: [SchemaObjectSummary], _ looks: TableLooks) async throws -> [SchemaSnapshot.Object] {
        let refs = chunk.map(\.ref)
        // A harvest reads them under the search path of the account.
        let readsTwice = readsListed && engine == .postgres
        let (listed, rules, details) = try await withCatalogReads(
            on: introspector
        ) { () async throws -> ([TableDetail], [TableRef: TableRules], [TableDetail]) in
            var listed: [TableDetail] = []
            if readsTwice { listed = try await introspector.tableDetails(refs) }
            try Task.checkCancellation()
            let rules = try await introspector.tableRules(refs, looks: looks)
            try Task.checkCancellation()
            return (listed, rules, try await introspector.tableDetails(refs))
        }
        let byRef = Dictionary(details.map { ($0.ref, $0) }, uniquingKeysWith: { first, _ in first })
        let listedByRef = Dictionary(listed.map { ($0.ref, $0) }, uniquingKeysWith: { first, _ in first })
        return chunk.map { summary in
            guard let detail = byRef[summary.ref] else {
                return SchemaSnapshot.Object(key: Self.key(summary), definition: nil, rules: nil, unread: .noAnswer)
            }
            let definition = SchemaDefinition(exactly: detail)
            var object = SchemaSnapshot.Object(
                key: Self.key(summary), definition: definition, rules: rules[summary.ref]?.withoutPasswords()
            )
            if readsListed {
                let inHistory = SchemaDefinition(detail: listedByRef[summary.ref] ?? detail).withoutPasswords()
                if inHistory != definition { object.listed = inHistory }
            }
            return object
        }
    }

    private static func unread(_ summary: SchemaObjectSummary, _ error: any Error) -> SchemaSnapshot.Object {
        let driverError = error as? DriverError
        let reason = driverError?.detail ?? error.localizedDescription
        let unread: SchemaSnapshot.Unread = driverError?.isRefusal == true ? .refused(reason) : .failed(reason)
        return SchemaSnapshot.Object(key: key(summary), definition: nil, rules: nil, unread: unread)
    }

    private static func key(_ summary: SchemaObjectSummary) -> SchemaObjectKey {
        SchemaObjectKey(database: summary.ref.database, name: summary.ref.name, kind: summary.kind.rawValue)
    }

    private static func endsTheReading(_ error: any Error) -> Bool {
        switch error as? DriverError {
        case .connectionLost?, .connectionFailed?, .notConnected?, .cancelled?, .databaseChanged?: true
        case nil: error is CancellationError
        default: false
        }
    }
}

extension SchemaDefinition {
    /// With the whole type and default of each column, and without the
    /// passwords the default can hold. The stored definitions have neither.
    init(exactly detail: TableDetail) {
        let columns = detail.columns.map { column in
            Column(
                name: column.name, type: column.exactType ?? column.declaredType, nullable: column.isNullable,
                defaultValue: column.exactDefault ?? column.defaultValue, primaryKey: column.isPrimaryKey
            ).withoutPasswords()
        }
        self.init(columns: columns, indexes: detail.indexes.map { Index(name: $0.name, unique: $0.isUnique, columns: $0.columns) })
    }
}
