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

/// Where a read bounded by a row budget stopped, carried by its
/// `PageCursor`. `@unchecked Sendable` for the same reason as
/// `DynamoDBHTTPClient.DynamoDBPage`: immutable JSON.
struct DynamoDBReadPosition: @unchecked Sendable {
    /// The API that read the last page, with what it needs for the next one.
    enum Next: @unchecked Sendable {
        /// `NextToken` of ExecuteStatement.
        case token(String)
        /// `LastEvaluatedKey` of Query or Scan.
        case key([String: Any])
    }

    /// The connection that read so far. A position is only valid there: the
    /// same table name on another connection can be another account's table.
    let connectionID: UUID
    /// Nil when the table was read to its end and only `unread` is left.
    let next: Next?
    /// The columns the read reported; nil while no item has turned up.
    let columns: [ColumnMeta]?
    /// Items of the last page past the row budget. The next read delivers
    /// them first: they are paid for, and no request can start in the middle
    /// of a page.
    let unread: [[String: Any]]
}

public actor DynamoDBConnection: DriverConnection {
    public nonisolated let id = UUID()

    let client: DynamoDBHTTPClient
    private nonisolated let cancelBox = DynamoDBCancelBox()
    private var isClosed = false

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
    /// also bounds each `.rows` batch to the 500–1000 rows per batch that
    /// `ResultEvent.rows` specifies. Verified
    /// against dynamodb-local: a page's `Items` count can never exceed this,
    /// since DynamoDB stops evaluating once it hits `Limit`.
    static let batchSize = 1000

    /// The most requests one `executePage` sends. `Limit` counts the items
    /// evaluated, not those that match, so a page can be empty and still
    /// have a `NextToken`
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_ExecuteStatement.html).
    /// The read goes on past such pages; without a cap, a filter that matches
    /// nothing would evaluate, and bill, the whole table.
    static let maxRequestsPerPagedRead = 50

    /// `session` is a test's stub; without one the client makes its own.
    init(config: ConnectionConfig, session: URLSession? = nil) async throws {
        self.client = try DynamoDBHTTPClient(config: config, session: session.map(HTTPDriverSession.init(session:)))
        // Fail fast, as QdrantDriver.connect() does: an HTTP client has no
        // TCP-handshake-time failure the way Postgres/MySQL do.
        guard await client.ping() else {
            throw DriverError.connectionFailed("Could not reach DynamoDB (check host/region/credentials)")
        }
    }

 // MARK: - Execute

    /// How far a SELECT reads and where it starts.
    private struct ReadBounds {
        /// Nil reads to the end, however many pages that takes.
        let rowBudget: Int?
        let resume: DynamoDBReadPosition?

        /// `Limit` of every request. It stays the same while the rows still
        /// missing shrink, because it counts evaluated items: with a filter
        /// that matches one item in ten, asking only for what is missing
        /// brings in a tenth of it each time, and the request cap would end
        /// the read before its budget is filled. What a page returns past
        /// the budget is kept in `DynamoDBReadPosition.unread`.
        var pageLimit: Int { min(DynamoDBConnection.batchSize, rowBudget ?? .max) }
        var requestCap: Int { rowBudget == nil ? .max : DynamoDBConnection.maxRequestsPerPagedRead }
    }

    public nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        stream(sql, bounds: ReadBounds(rowBudget: nil, resume: nil))
    }

    private nonisolated func stream(_ sql: String, bounds: ReadBounds) -> AsyncThrowingStream<ResultEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.run(sql: sql, bounds: bounds, continuation: continuation)
            }
            cancelBox.current = task
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func run(
        sql: String, bounds: ReadBounds, continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation
    ) async {
        guard !isClosed else {
            continuation.finish(throwing: DriverError.notConnected)
            return
        }
        switch Self.classify(sql) {
        case .transactionControl:
            // The app's own writes send none, since
            // `PartiQLDialect.transactions` is `.none`. One typed in the
            // editor or held by a script is refused here, because DynamoDB's
            // own syntax error does not say that the statements around it
            // are saved one by one.
            continuation.finish(throwing: DriverError.transactionStatementUnsupported(by: DynamoDBDriver.displayName))
        case .select:
            await runSelect(sql: sql, bounds: bounds, continuation: continuation)
        case .write, .other:
            // DDL / anything this driver doesn't specially recognize runs
            // once, unpaginated — DynamoDB's own error surfaces if it isn't
            // valid PartiQL (ExecuteStatement has no DDL surface anyway).
            await runWrite(sql: sql, continuation: continuation)
        }
    }

    /// Streams the pages of a SELECT as batches of ≤1000 rows, one request
    /// after another since DynamoDB cannot seek (`serverSideCursor`), up to
    /// `bounds`.
    ///
    /// PartiQL (`ExecuteStatement`, following `NextToken`) is always tried
    /// first. When IAM denies `dynamodb:PartiQLSelect` and the statement
    /// is a page of the grid, the same rows come from `Query` or `Scan`
    /// instead. A PartiQL SELECT without the partition key in its WHERE clause
    /// is itself a full-table scan, so the result does not change
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ql-reference.select.html).
    /// What neither can answer keeps the PartiQL error (see
    /// `NativeSelect.read`).
    ///
    /// A resumed read stays on the API it stopped in, since neither accepts
    /// the other's position, and either without one would start over and
    /// deliver the first rows again.
    private func runSelect(
        sql: String, bounds: ReadBounds, continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation
    ) async {
        let clock = ContinuousClock()
        let started = clock.now
        let select = PartiQLNativeTranslation.select(sql)
        var yielded = false
        do {
            var native: DynamoDBRead?
            if let select {
                if let resume = bounds.resume {
                    if case .key = resume.next { native = try await nativeRead(select) }
                } else if deniedPartiQL.contains(DeniedPartiQL(action: .select, table: select.table)) {
                    native = try await nativeReadIfDescribed(select)
                }
            }
            let end: ReadEnd
            if let native {
                end = try await streamNative(native, bounds: bounds, continuation: continuation, yielded: &yielded)
            } else {
                do {
                    end = try await streamPartiQL(
                        sql: sql, bounds: bounds, continuation: continuation, yielded: &yielded
                    )
                } catch {
                    guard let select, bounds.resume == nil, !yielded, Self.isPartiQLAccessDenied(error),
                          let native = try await nativeReadIfDescribed(select)
                    else { throw error }
                    end = try await streamNative(native, bounds: bounds, continuation: continuation, yielded: &yielded)
                    deniedPartiQL.insert(DeniedPartiQL(action: .select, table: select.table))
                }
            }
            // rowsAffected is a DML concept (matches SQLite/Postgres: nil for SELECT).
            continuation.yield(.complete(QueryStats(
                rowsAffected: nil, duration: clock.now - started,
                resume: end.position.map { PageCursor(sql: sql, position: $0) },
                consumedCapacity: end.consumedCapacity
            )))
            continuation.finish()
        } catch {
            continuation.finish(throwing: Self.mapError(error))
        }
    }

    private func streamPartiQL(
        sql: String, bounds: ReadBounds,
        continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation, yielded: inout Bool
    ) async throws -> ReadEnd {
        try await streamPages(bounds: bounds, continuation: continuation, yielded: &yielded) { position in
            var token: String?
            if case .token(let value) = position { token = value }
            let page = try await self.client.executeStatement(
                sql, nextToken: token, limit: bounds.pageLimit, effect: .reads
            )
            return Page(
                items: page.items, next: page.nextToken.map { .token($0) }, consumedCapacity: page.consumedCapacity
            )
        }
    }

    /// The keys decide between Query and Scan, so they are read for a filter
    /// or an order.
    private func nativeRead(_ select: NativeSelect) async throws -> DynamoDBRead? {
        guard !select.isWholeTable else { return DynamoDBRead(table: select.table) }
        // No key makes an order without a filter possible.
        guard !select.filters.isEmpty else { return nil }
        return select.read(keys: try await client.tableDetails(of: select.table).keys)
    }

    /// Nil also when the keys cannot be read: PartiQL's own error then says
    /// more. Throws only when the read was stopped meanwhile.
    private func nativeReadIfDescribed(_ select: NativeSelect) async throws -> DynamoDBRead? {
        do {
            return try await nativeRead(select)
        } catch {
            if Task.isCancelled { throw DriverError.cancelled }
            return nil
        }
    }

    private func streamNative(
        _ read: DynamoDBRead, bounds: ReadBounds,
        continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation, yielded: inout Bool
    ) async throws -> ReadEnd {
        try await streamPages(bounds: bounds, continuation: continuation, yielded: &yielded) { position in
            // Only the key of the previous page is needed; a cursor that
            // kept the page would keep its items in memory too.
            var previous: DynamoDBHTTPClient.ScanPage?
            if case .key(let key) = position {
                previous = DynamoDBHTTPClient.ScanPage(items: [], lastEvaluatedKey: key, consumedCapacity: nil)
            }
            let page = try await self.client.page(of: read, limit: bounds.pageLimit, after: previous)
            return Page(
                items: page.items, next: page.lastEvaluatedKey.map { .key($0) }, consumedCapacity: page.consumedCapacity
            )
        }
    }

    /// One page handed from `streamPartiQL`/`streamNative` to `streamPages`.
    /// `@unchecked Sendable` for the same reason as
    /// `DynamoDBHTTPClient.DynamoDBPage`: immutable JSON. Swift 6.1 treats
    /// the `fetch` closure's result as crossing an isolation boundary and
    /// rejects a bare `[[String: Any]]`.
    private struct Page: @unchecked Sendable {
        let items: [[String: Any]]
        let next: DynamoDBReadPosition.Next?
        let consumedCapacity: Double?
    }

    /// How a read ended.
    private struct ReadEnd {
        /// Nil when nothing is left to read.
        let position: DynamoDBReadPosition?
        /// Nil when no response reported any.
        let consumedCapacity: Double?
    }

    /// The page loop shared by PartiQL and the item API. Columns come from the union of
    /// attribute names in the FIRST non-empty page. A later page that
    /// introduces an attribute the first page never had is a known
    /// limitation: items are inherently schema-flexible in DynamoDB, and
    /// `ResultEvent` commits to one `.columns` event up front, so such extra
    /// attributes are dropped from the row rather than corrupting column
    /// alignment. A resumed read keeps the columns of the read it continues
    /// for the same reason. An empty page is skipped. `yielded` turns true on
    /// the first event sent, after which a fallback would duplicate rows.
    ///
    /// The loop ends at the end of the table, at the row budget or at the
    /// request cap, whichever comes first.
    private func streamPages(
        bounds: ReadBounds,
        continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation,
        yielded: inout Bool,
        fetch: (DynamoDBReadPosition.Next?) async throws -> Page
    ) async throws -> ReadEnd {
        var columns = bounds.resume?.columns
        var items = bounds.resume?.unread ?? []
        var next = bounds.resume?.next
        var reachedEnd = bounds.resume != nil && next == nil
        var missingRows = bounds.rowBudget ?? .max
        var requests = 0
        var consumedCapacity: Double?

        while missingRows > 0 {
            if items.isEmpty {
                guard !reachedEnd, requests < bounds.requestCap else { break }
                let page = try await fetch(next)
                requests += 1
                items = page.items
                next = page.next
                reachedEnd = page.next == nil
                if let units = page.consumedCapacity { consumedCapacity = (consumedCapacity ?? 0) + units }
                continue
            }
            let shown = columns ?? Set(items.flatMap(\.keys)).sorted().map {
                ColumnMeta(name: $0, declaredType: DynamoDBWire.declaredType(of: $0, firstBatch: items))
            }
            columns = shown
            if !yielded {
                continuation.yield(.columns(shown))
                yielded = true
            }
            let order = shown.map(\.name)
            let batch = items.prefix(missingRows)
            continuation.yield(.rows(batch.map { DynamoDBWire.row(from: $0, columnOrder: order) }))
            missingRows -= batch.count
            items.removeFirst(batch.count)
        }

        let isDone = reachedEnd && items.isEmpty
        return ReadEnd(
            position: isDone ? nil : DynamoDBReadPosition(
                connectionID: id, next: next, columns: columns, unread: items
            ),
            consumedCapacity: consumedCapacity
        )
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
                    // Never sent again: an UPDATE can add to a number, and
                    // an INSERT that was carried out is refused as a
                    // duplicate.
                    _ = try await client.executeStatement(rewritten, nextToken: nil, limit: nil, effect: .writes)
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
        let firstWord = trimmed.prefix(while: { !$0.isWhitespace && $0 != ";" }).uppercased()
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
              case .queryFailed(let message, _, _) = driverError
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

extension DynamoDBConnection: DynamoDBItemRequesting {
    /// Read anew on each call: the counts change, and so does the list of
    /// indexes.
    public func tableDetails(of table: String) async throws -> DynamoDBTableDetails {
        try await whileOpen { try await $0.tableDetails(of: table) }
    }

    public func send(_ request: DynamoDBItemRequest) async throws -> DynamoDBItemResponse {
        try await whileOpen { try await $0.send(request) }
    }

    /// Runs in the calling task and stays out of `cancelBox`, which holds one
    /// task for the whole connection: a Stop in one tab would end the request
    /// of another.
    private func whileOpen<T: Sendable>(_ work: @Sendable (DynamoDBHTTPClient) async throws -> T) async throws -> T {
        guard !isClosed else { throw DriverError.notConnected }
        do {
            return try await work(client)
        } catch {
            throw Self.mapError(error)
        }
    }
}

extension DynamoDBConnection: PagedReading {
    public nonisolated func executePage(
        _ sql: String, rowBudget: Int, resume: PageCursor?
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        guard let resume else { return stream(sql, bounds: ReadBounds(rowBudget: rowBudget, resume: nil)) }
        guard let position = resume.position as? DynamoDBReadPosition, position.connectionID == id else {
            return AsyncThrowingStream {
                $0.finish(throwing: DriverError.unsupported(
                    "These rows were read on another connection. Run the statement again to load more"
                ))
            }
        }
        return stream(sql, bounds: ReadBounds(rowBudget: rowBudget, resume: position))
    }
}
