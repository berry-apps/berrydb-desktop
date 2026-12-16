import BerryDriverKit
import Foundation

/// Cancellation state reachable from outside the actor — same reasoning as
/// `PostgresCancelBox`/`QdrantCancelBox`:
/// `cancelCurrentQuery()` must work while the actor is busy awaiting HTTP.
private final class DynamoDBCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    var current: Task<Void, Never>? {
        get { lock.lock(); defer { lock.unlock() }; return task }
        set { lock.lock(); defer { lock.unlock() }; task = newValue }
    }
}

public actor DynamoDBConnection: DriverConnection {
    public nonisolated let id = UUID()

    private let client: DynamoDBHTTPClient
    private nonisolated let cancelBox = DynamoDBCancelBox()
    private var isClosed = false
    private let ownedSession: Bool

    private struct DeniedPartiQL: Hashable {
        let action: PartiQLAction
        let table: String
    }

    /// PartiQL denials remembered per action and table. Least-privilege IAM
    /// policies often grant Scan/PutItem/UpdateItem/DeleteItem but not
    /// `dynamodb:PartiQL*`, and are frequently scoped per table, so a denial
    /// on one table says nothing about another. PartiQL stays the first
    /// attempt, so everything that works today is untouched. After a denial
    /// whose native replacement succeeded, the statements of that kind on that
    /// table which BerryDB generated go straight to the native item API for the
    /// rest of the connection. A failed replacement is not remembered.
    private var deniedPartiQL: Set<DeniedPartiQL> = []

    /// Partition-key name per table, for native INSERT (one DescribeTable per table).
    private var partitionKeys: [String: String] = [:]

    /// Key schema per table, read by one DescribeTable and reused by every
    /// partition query on the connection. Safe without invalidation: DynamoDB
    /// does not change a table's key attributes in place. Adding or removing a
    /// global secondary index is a table update
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_UpdateTable.html),
    /// so a connection opened before one sees the old index list until it
    /// reconnects, as the partition-key cache above already does.
    private var keySchemas: [String: DynamoDBKeySchema] = [:]

    /// Page-size hint for `ExecuteStatement`'s request-level `Limit` field —
    /// also bounds each `.rows` batch to N3's 500–1000 range. Verified
    /// against dynamodb-local: a page's `Items` count can never exceed this,
    /// since DynamoDB stops evaluating once it hits `Limit`.
    static let batchSize = 1000

    /// `session` is a test's stub; without one the connection makes its
    /// own, which checks the profile's host through an SSH tunnel, and
    /// invalidates it on close so its delegate is released.
    init(config: ConnectionConfig, session: URLSession? = nil) async throws {
        self.ownedSession = session == nil
        self.client = try DynamoDBHTTPClient(config: config, session: session ?? HTTPDriverSession.make(for: config))
        // Fail fast, as QdrantDriver.connect() does: an HTTP client has no
        // TCP-handshake-time failure the way Postgres/MySQL do.
        guard await client.ping() else {
            if ownedSession { client.session.finishTasksAndInvalidate() }
            throw DriverError.connectionFailed("Could not reach DynamoDB (check host/region/credentials)")
        }
    }

 // MARK: - Execute

    public nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.run(sql: sql, continuation: continuation)
            }
            cancelBox.current = task
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func run(sql: String, continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation) async {
        guard !isClosed else {
            continuation.finish(throwing: DriverError.notConnected)
            return
        }
        switch Self.classify(sql) {
        case .transactionControl:
            // TransactWriteItems (≤25 items) is DynamoDB's real atomic
            // mechanism — PartiQL has no BEGIN/COMMIT/ROLLBACK statement at
            // all. `ChangeSet.apply` (BerryCore, untouched) still wraps every
            // run in that text because `capabilities.transactions == true`
 // (required to match's table exactly).
            // Treated as a client-side no-op: no network call, no real
            // atomicity or rollback — a documented gap, not a silent lie.
 // See
            continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: .zero)))
            continuation.finish()
        case .select:
            await runSelect(sql: sql, continuation: continuation)
        case .write, .other:
            // DDL / anything this driver doesn't specially recognize runs
            // once, unpaginated — DynamoDB's own error surfaces if it isn't
            // valid PartiQL (ExecuteStatement has no DDL surface anyway).
            await runWrite(sql: sql, continuation: continuation)
        }
    }

    /// Streams every page of a SELECT as batches of ≤1000 rows —
    /// sequential paging, no seek (`serverSideCursor`).
    ///
    /// PartiQL (`ExecuteStatement`, following every `NextToken`) is always
    /// tried first. When IAM denies `dynamodb:PartiQLSelect` and the statement
    /// is the grid's unfiltered `SELECT * FROM "T"`, the same rows come from
    /// `Scan` instead. A PartiQL SELECT without a WHERE clause is itself a
    /// full-table scan, so the result does not change
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ql-reference.select.html). Filtered, sorted or projected SELECTs keep the
    /// PartiQL error (see `PartiQLNativeTranslation` for why).
    private func runSelect(
        sql: String, continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation
    ) async {
        let clock = ContinuousClock()
        let started = clock.now
        let scanTable = PartiQLNativeTranslation.scanTable(sql)
        var yielded = false
        do {
            if let scanTable, deniedPartiQL.contains(DeniedPartiQL(action: .select, table: scanTable)) {
                try await streamScan(table: scanTable, continuation: continuation, yielded: &yielded)
            } else {
                do {
                    try await streamPartiQL(sql: sql, continuation: continuation, yielded: &yielded)
                } catch {
                    guard let scanTable, !yielded, Self.isPartiQLAccessDenied(error) else { throw error }
                    try await streamScan(table: scanTable, continuation: continuation, yielded: &yielded)
                    deniedPartiQL.insert(DeniedPartiQL(action: .select, table: scanTable))
                }
            }
            // rowsAffected is a DML concept (matches SQLite/Postgres: nil for SELECT).
            continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: clock.now - started)))
            continuation.finish()
        } catch {
            continuation.finish(throwing: Self.mapError(error))
        }
    }

    private func streamPartiQL(
        sql: String, continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation, yielded: inout Bool
    ) async throws {
        var nextToken: String?
        var finished = false
        try await streamPages(continuation: continuation, yielded: &yielded) {
            guard !finished else { return nil }
            let page = try await self.client.executeStatement(sql, nextToken: nextToken, limit: Self.batchSize)
            nextToken = page.nextToken
            finished = page.nextToken == nil
            return ItemBatch(items: page.items)
        }
    }

    private func streamScan(
        table: String, continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation, yielded: inout Bool
    ) async throws {
        var previous: DynamoDBHTTPClient.ScanPage?
        var finished = false
        try await streamPages(continuation: continuation, yielded: &yielded) {
            guard !finished else { return nil }
            let page = try await self.client.scan(table: table, limit: Self.batchSize, after: previous)
            previous = page
            finished = page.lastEvaluatedKey == nil
            return ItemBatch(items: page.items)
        }
    }

    /// One page of raw items handed from `streamPartiQL`/`streamScan` to
    /// `streamPages`. `@unchecked Sendable` for the same reason as
    /// `DynamoDBHTTPClient.DynamoDBPage`: an immutable JSON array. Swift 6.1
    /// treats the `nextPage` closure's result as crossing an isolation
    /// boundary and rejects a bare `[[String: Any]]`.
    private struct ItemBatch: @unchecked Sendable {
        let items: [[String: Any]]
    }

    /// The page loop shared by PartiQL and Scan. Columns come from the union of
    /// attribute names in the FIRST non-empty page. A later page that
    /// introduces an attribute the first page never had is a known
    /// limitation: items are inherently schema-flexible in DynamoDB, and
    /// `ResultEvent` commits to one `.columns` event up front, so such extra
    /// attributes are dropped from the row rather than corrupting column
    /// alignment. `nextPage` returns nil once exhausted; an empty page is
    /// skipped. `yielded` turns true on the first event sent, after which a
    /// fallback would duplicate rows.
    private func streamPages(
        continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation,
        yielded: inout Bool,
        nextPage: () async throws -> ItemBatch?
    ) async throws {
        var columnOrder: [String]?
        while let batch = try await nextPage() {
            let items = batch.items
            guard !items.isEmpty else { continue }
            if columnOrder == nil {
                let order = Set(items.flatMap(\.keys)).sorted()
                columnOrder = order
                continuation.yield(.columns(order.map {
                    ColumnMeta(name: $0, declaredType: DynamoDBWire.declaredType(of: $0, firstBatch: items))
                }))
                yielded = true
            }
            let order = columnOrder!
            continuation.yield(.rows(items.map { DynamoDBWire.row(from: $0, columnOrder: order) }))
        }
    }

    /// Singleton INSERT/UPDATE/DELETE. DynamoDB PartiQL can only ever touch
    /// one item per statement, so there is never a second page to follow.
    ///
    /// The fallback rule is the same as `runSelect`'s: PartiQL first. When IAM
    /// denies the statement's `dynamodb:PartiQL*` action and the text is one
    /// that ChangeSet generated, it is replayed through
    /// PutItem/UpdateItem/DeleteItem, with conditions that keep PartiQL's
    /// semantics (`NativeWriteRequest.make`). History, DangerGuard and the SQL
    /// preview still see the PartiQL text; the native call is an execution
    /// detail of this driver.
    private func runWrite(
        sql: String, continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation
    ) async {
        let clock = ContinuousClock()
        let started = clock.now
        let native = PartiQLNativeTranslation.write(sql)
        do {
            if let native, deniedPartiQL.contains(DeniedPartiQL(action: native.partiQLAction, table: native.table)) {
                try await performNative(native)
            } else {
                do {
                    let rewritten = PartiQLInsertRewriter.rewrite(sql)
                    _ = try await client.executeStatement(rewritten, nextToken: nil, limit: nil)
                } catch {
                    guard let native, Self.isPartiQLAccessDenied(error) else { throw error }
                    try await performNative(native)
                    deniedPartiQL.insert(DeniedPartiQL(action: native.partiQLAction, table: native.table))
                }
            }
            // No rowsAffected: neither ExecuteStatement nor the item API
            // reports a count for writes — same "not exposed" precedent as
            // Postgres; the UI shows "OK" + duration.
            continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: clock.now - started)))
            continuation.finish()
        } catch {
            continuation.finish(throwing: Self.mapError(error))
        }
    }

    /// Internal (not private) so `DynamoDBConformanceTests` can check
    /// native/PartiQL parity against dynamodb-local. dynamodb-local enforces
    /// no IAM, so it can never produce the denial that reaches this in production.
    func performNative(_ write: NativeWrite) async throws {
        var partitionKey: String?
        if case .insert(let table, _) = write {
            partitionKey = try await cachedPartitionKey(of: table)
        }
        try await client.nativeWrite(NativeWriteRequest.make(for: write, partitionKey: partitionKey))
    }

    private func cachedPartitionKey(of table: String) async throws -> String {
        if let known = partitionKeys[table] { return known }
        guard let name = try await client.partitionKeyName(of: table) else {
            throw DriverError.queryFailed(message: "DescribeTable returned no HASH key for \(table)", code: nil)
        }
        partitionKeys[table] = name
        return name
    }

    private enum StatementKind {
        case select, write, transactionControl, other
    }

    private static func classify(_ sql: String) -> StatementKind {
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstWord = trimmed.prefix(while: { !$0.isWhitespace }).uppercased()
        switch firstWord {
        case "SELECT": return .select
        case "INSERT", "UPDATE", "DELETE": return .write
        case "BEGIN", "COMMIT", "ROLLBACK", "START", "SAVEPOINT", "RELEASE": return .transactionControl
        default: return .other
        }
    }

    /// `DynamoDBHTTPClient.mapError` renders `"<ExceptionType>: <Message>"`.
    /// AWS names the denied action in the message for identity-policy,
    /// explicit-deny and SCP denials alike ("…not authorized to perform:
    /// dynamodb:PartiQLSelect on resource…"); see
    /// https://docs.aws.amazon.com/IAM/latest/UserGuide/troubleshoot_access-denied.html.
    static func isPartiQLAccessDenied(_ error: Error) -> Bool {
        guard let driverError = error as? DriverError,
              case .queryFailed(let message, _) = driverError
        else { return false }
        return message.hasPrefix("AccessDeniedException:") && message.contains("dynamodb:PartiQL")
    }

    private static func mapError(_ error: Error) -> DriverError {
        if let driverError = error as? DriverError { return driverError }
        if error is CancellationError { return .cancelled }
        return .queryFailed(message: error.localizedDescription, code: nil)
    }

    // MARK: - Control

    /// Client-side only (capabilities.cancelQuery == false, matching
 /// — DynamoDB has no
    /// server-side query-cancel API. Cancelling the Task stops the
    /// pagination loop / aborts the in-flight HTTP request; it does not (and
    /// architecturally cannot) tell DynamoDB to stop evaluating server-side.
    public nonisolated func cancelCurrentQuery() {
        cancelBox.current?.cancel()
    }

    /// DynamoDB has no database/schema concept (multipleDatabases == false,
 /// — same posture as SQLite's single-database-per-connection.
    public func setDatabase(_ name: String) async throws {
        throw DriverError.unsupported("DynamoDB has no database/schema concept — each table is independent")
    }

    public nonisolated var introspector: any Introspector {
        DynamoDBIntrospector(client: client)
    }

    public func ping() async -> Bool {
        guard !isClosed else { return false }
        return await client.ping()
    }

    public func close() async {
        isClosed = true
        cancelBox.current?.cancel()
        if ownedSession { client.session.finishTasksAndInvalidate() }
    }
}

extension DynamoDBConnection: PartitionQuerying {
    public func keySchema(of table: String) async throws -> DynamoDBKeySchema {
        guard !isClosed else { throw DriverError.notConnected }
        if let known = keySchemas[table] { return known }
        let client = self.client
        let schema = try await cancellable { try await client.keySchema(of: table) }
        keySchemas[table] = schema
        return schema
    }

    public func queryPartition(_ query: DynamoDBPartitionQuery) async throws -> DynamoDBQueryPage {
        let schema = try await keySchema(of: query.table)
        let request: DynamoDBQueryRequestBody
        do {
            request = try DynamoDBPartitionQueryRequest.body(for: query, schema: schema)
        } catch {
            throw Self.mapError(error)
        }
        let client = self.client
        return try await cancellable { try await client.query(request) }
    }

    /// Runs `work` as a task registered in `cancelBox`, so `cancelCurrentQuery()`
    /// aborts its in-flight HTTP request the way it aborts `execute`. `cancelBox`
    /// holds a `Task<Void, Never>`, so the registered task forwards its
    /// cancellation to the one doing the work. Cancelling the calling task is the
    /// reliable way to stop a multi-leg call (it reaches every leg);
    /// `cancelCurrentQuery()` reaches only the leg in flight, so one issued between
    /// the `DescribeTable` and `Query` legs is lost.
    private func cancellable<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        guard !isClosed else { throw DriverError.notConnected }
        let task = Task { try await work() }
        cancelBox.current = Task {
            await withTaskCancellationHandler {
                _ = await task.result
            } onCancel: {
                task.cancel()
            }
        }
        do {
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch {
            throw Self.mapError(error)
        }
    }
}
