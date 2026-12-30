import BerryDriverKit
import Foundation
import os

public actor LibSQLConnection: TransactionStateReporting, TransactionLosingOnStop, ParameterBinding {
    public nonisolated let id = UUID()
    private nonisolated let client: LibSQLHTTPClient
    private let turn = ConnectionTurn()
    private var isClosed = false
    private var activeBaton: String?
    private var stickyBaseURL: URL?
    private var hasLostTransaction = false
    /// The server evaluates the `is_autocommit` batch condition, so a script
    /// learns from the server where a transaction was open. Set once, by
    /// `detectAutocommitCondition()` at connect.
    private var supportsAutocommitCondition = false

    static let batchSize = 500
    private static let log = Logger(subsystem: "dev.berrydb", category: "libsql")

    init(
        baseURL: URL,
        authToken: String?,
        tlsMode: TLSMode,
        timeoutSeconds: TimeInterval,
        maxResponseBytes: Int = LibSQLHTTPClient.defaultMaxResponseBytes,
        sessionConfiguration: URLSessionConfiguration? = nil
    ) {
        self.client = LibSQLHTTPClient(
            baseURL: baseURL,
            authToken: authToken,
            tlsMode: tlsMode,
            timeoutSeconds: timeoutSeconds,
            maxResponseBytes: maxResponseBytes,
            sessionConfiguration: sessionConfiguration
        )
    }

    func verifyConnection() async throws {
        guard !isClosed else { throw DriverError.notConnected }
        let response = try await client.executePipeline(
            [.execute(HranaStatement(sql: "SELECT 1", args: nil, want_rows: true)), .close],
            baton: nil,
            stickyBaseURL: nil,
            effect: .reads,
            isHandshake: true
        )
        guard let first = response.results.first else {
            throw DriverError.connectionFailed("Empty pipeline response during libSQL handshake")
        }
        if first.type == "error", let payload = first.error {
            throw LibSQLHTTPClient.mapHranaError(payload)
        }
    }

    /// Learns whether the server accepts the `is_autocommit` batch condition
    /// with a batch of one `SELECT 1` under that condition on a fresh stream,
    /// which is in autocommit, so the step runs on a server that understands
    /// it. Hrana 3 added the condition (the spec linked on
    /// `HranaBatchCondition`, "Conditions"), and
    /// sqld refuses it on an older protocol version (`proto_cond_to_cond` in
    /// https://github.com/tursodatabase/libsql/blob/libsql-server-v0.24.33/libsql-server/src/hrana/batch.rs).
    /// A separate pipeline, so a server that rejects the condition still
    /// connects. Any answer but a step that ran counts as unsupported, and a
    /// user's batch is never sent with the condition to find out, because a
    /// batch the server rejected may have partly run.
    func detectAutocommitCondition() async {
        guard !isClosed else { return }
        let probe = HranaBatch(steps: [
            HranaBatchStep(condition: .isAutocommit, stmt: HranaStatement(sql: "SELECT 1", args: nil, want_rows: false)),
        ])
        let response = try? await client.executePipeline(
            [.batch(probe), .close], baton: nil, stickyBaseURL: nil, effect: .reads
        )
        if case .batch(let result)? = response?.results.first?.response,
           case .some(.some) = result.step_results.first {
            supportsAutocommitCondition = true
            return
        }
        supportsAutocommitCondition = false
        Self.log.notice("""
        libSQL server did not run a batch step under the is_autocommit condition; scripts fall back to \
        reading transaction keywords, which cannot see a transaction a failing step rolls back on its own
        """)
    }

    // MARK: - DriverConnection

    public nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        StatementTurn.stream { await self.run(sql: sql, statement: $0, continuation: $1) }
    }

    public nonisolated func execute(
        _ sql: String, binding: [TypedParameter], in database: String?
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        StatementTurn.stream {
            await self.run(sql: sql, parameters: binding.map(\.value), statement: $0, continuation: $1)
        }
    }

    public nonisolated func cancelCurrentQuery() {
        client.cancelCurrentRequest()
    }

    public func setDatabase(_ name: String) async throws {
        throw DriverError.unsupported("libSQL has a single database per connection")
    }

    public nonisolated var introspector: any Introspector {
        LibSQLIntrospector(connection: self)
    }

    public func ping() async -> Bool {
        guard !isClosed else { return false }
        do {
            try await verifyConnection()
            return true
        } catch {
            return false
        }
    }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        hasLostTransaction = false
        let baton = activeBaton
        let sticky = stickyBaseURL
        activeBaton = nil
        stickyBaseURL = nil
        if let baton {
            await closeBatonBestEffort(baton: baton, stickyBaseURL: sticky)
        }
        client.invalidate()
    }

    // MARK: - TransactionStateReporting

    /// A transaction is open while the connection keeps a stream whose
    /// transaction the server reported open, and while a lost transaction
    /// still waits for `ROLLBACK`: the user's view of the session has a
    /// transaction in both. Read from what the last run stored, without a
    /// round trip and without waiting for a running statement.
    public func serverTransactionState() -> ServerTransactionState {
        activeBaton != nil || hasLostTransaction ? .open : .none
    }

    // MARK: - TransactionLosingOnStop

    /// A baton is good for one request, and the answer to that request brings
    /// the next one
    /// (https://github.com/tursodatabase/libsql/blob/main/docs/HRANA_3_SPEC.md).
    /// A request that is cancelled has no answer, so the stream and its
    /// transaction are gone. One that is lost already is not counted.
    public func losesTransactionOnStop() -> Bool { activeBaton != nil }

    public nonisolated var mayLoseTransactionOnStop: Bool { true }

    // MARK: - Internal query helpers for introspection

    func queryAll(_ sql: String, binds: [SQLParameter] = []) async throws -> [[BerryValue]] {
        try await queryBatch([(sql: sql, binds: binds)]).first ?? []
    }

    func queryBatch(_ queries: [(sql: String, binds: [SQLParameter])]) async throws -> [[[BerryValue]]] {
        let results = try await queryBatchAllowingStepErrors(queries)
        return try results.map { try $0.get() }
    }

    /// A statement that the server refused has its error in the answer.
    /// Throws when the answer as a whole is not one to these statements.
    func queryBatchAllowingStepErrors(
        _ queries: [(sql: String, binds: [SQLParameter])]
    ) async throws -> [Result<[[BerryValue]], DriverError>] {
        guard !isClosed else { throw DriverError.notConnected }
        guard !queries.isEmpty else { return [] }
        var requests: [HranaStreamRequest] = try queries.map { item in
            let args: [HranaValue]? = item.binds.isEmpty ? nil : try item.binds.map(HranaValue.from)
            return .execute(HranaStatement(sql: item.sql, args: args, want_rows: true))
        }
        requests.append(.close)
        let response = try await client.executePipeline(
            requests,
            baton: nil,
            stickyBaseURL: nil,
            effect: .reads,
            isUserQuery: false
        )
        // An answer for each request, in their order
        // (https://github.com/tursodatabase/libsql/blob/main/docs/HRANA_3_SPEC.md).
        // One that is missing or answers something else says nothing about the
        // database. Read as no rows it would mean that there is nothing.
        guard response.results.count >= queries.count else { throw DriverError.incompleteCatalogAnswer }
        return try response.results.prefix(queries.count).map { outcome in
            if let error = outcome.error { return .failure(LibSQLHTTPClient.mapHranaError(error)) }
            guard case .execute(let result) = outcome.response else { throw DriverError.incompleteCatalogAnswer }
            return .success(result.rows.map { row in row.map { $0.toBerryValue() } })
        }
    }

    // MARK: - Execution

    private func run(
        sql: String, parameters: [SQLParameter] = [], statement: StatementTurn,
        continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation
    ) async {
        await turn.take()
        defer { turn.give() }

        guard statement.begin() else {
            continuation.finish(throwing: DriverError.cancelled)
            return
        }
        guard !isClosed else {
            continuation.finish(throwing: DriverError.notConnected)
            return
        }
        // The server compiles the text with SQLite, which reads up to the
        // first null character whatever length it is given
        // (https://www.sqlite.org/c3ref/prepare.html).
        do { try StatementText.requireWhole(sql) } catch { return continuation.finish(throwing: error) }

        let statements = LibSQLSQLLexer.splitStatements(sql)
        guard !statements.isEmpty else {
            continuation.finish()
            return
        }

        if hasLostTransaction {
            if statements.count == 1 && Self.isFullRollback(statements[0]) {
                hasLostTransaction = false
                continuation.yield(.complete(QueryStats(rowsAffected: 0, duration: .zero)))
                continuation.finish()
                return
            }
            continuation.finish(throwing: Self.lostTransactionBlockedError())
            return
        }

        let previousBaton = activeBaton
        let previousStickyURL = stickyBaseURL
        let startedInTransaction = previousBaton != nil
        let mightStayInTransaction = startedInTransaction || Self.mayStartTransaction(statements)
        // Probe steps go between a script's statements only where a
        // transaction can be open, so an autocommit script keeps the plain
        // batch, and only on a server known to evaluate the condition.
        let probesTransaction = statements.count > 1 && mightStayInTransaction && supportsAutocommitCondition

        let args: [HranaValue]?
        do {
            guard parameters.isEmpty || statements.count == 1 else {
                throw DriverError.unsupported("values for more than one statement at a time")
            }
            args = parameters.isEmpty ? nil : try parameters.map(HranaValue.from)
        } catch {
            continuation.finish(throwing: error)
            return
        }
        let primaryRequest: HranaStreamRequest
        if statements.count == 1 {
            primaryRequest = .execute(HranaStatement(sql: statements[0], args: args, want_rows: true))
        } else {
            primaryRequest = .batch(Self.scriptBatch(statements, probesTransaction: probesTransaction))
        }

        let requests: [HranaStreamRequest] = mightStayInTransaction
            ? [primaryRequest, .getAutocommit]
            : [primaryRequest, .close]

        let effect = Self.effect(of: statements, inTransaction: startedInTransaction)
        let clock = ContinuousClock()
        let started = clock.now

        do {
            let response = try await client.executePipeline(
                requests,
                baton: previousBaton,
                stickyBaseURL: previousStickyURL,
                effect: effect,
                isUserQuery: true
            )

            var nextBaton = response.baton.flatMap { $0.isEmpty ? nil : $0 }
            var rawBaseURL = response.base_url
            var isAutocommitAfter: Bool?
            if mightStayInTransaction,
               response.results.count >= 2,
               case .getAutocommit(let isAutocommit) = response.results[1].response {
                isAutocommitAfter = isAutocommit
            }
            var scriptResult: HranaBatchResult?
            if case .batch(let result)? = response.results.first?.response {
                scriptResult = result
            }
            let failedStatement = scriptResult.flatMap {
                Self.firstFailedStatement($0, probesTransaction: probesTransaction)
            }

            // Without the `get_autocommit` result the server is asked again
            // on the stream it handed back. Each response carries a new baton
            // for the next request (the Hrana 3 spec, the `v3/pipeline`
            // endpoint), so the question goes with the baton just received
            // and the answer's baton is the one kept.
            if mightStayInTransaction, isAutocommitAfter == nil, let baton = nextBaton {
                let answer = await askAutocommit(
                    baton: baton, rawBaseURL: rawBaseURL, fallbackStickyURL: previousStickyURL
                )
                nextBaton = answer.baton
                rawBaseURL = answer.rawBaseURL
                isAutocommitAfter = answer.isAutocommit
            }

            let keepStreamOpen: Bool
            if !mightStayInTransaction {
                keepStreamOpen = false
            } else if let isAutocommitAfter {
                keepStreamOpen = !isAutocommitAfter
            } else if nextBaton == nil, startedInTransaction {
                // The stream is gone and nothing says the transaction ended
                // before it did; treating it as lost refuses statements that
                // would otherwise run in autocommit.
                keepStreamOpen = true
            } else {
                var model = LibSQLTransactionModel(inTransaction: startedInTransaction)
                _ = model.simulatedProbeResults(for: Array(statements[..<(failedStatement ?? statements.count)]))
                keepStreamOpen = model.inTransaction
            }

            var outcome = LibSQLTransactionOutcome.unchanged
            if let failedStatement, let isAutocommitAfter {
                let probes: [LibSQLProbeResult]
                if probesTransaction, let scriptResult {
                    probes = Self.probeResults(scriptResult, statementCount: statements.count)
                } else {
                    var model = LibSQLTransactionModel(inTransaction: startedInTransaction)
                    probes = model.simulatedProbeResults(for: Array(statements[...failedStatement]))
                }
                outcome = .afterBatch(
                    probeResults: probes,
                    failedIndex: failedStatement,
                    startedInTransaction: startedInTransaction,
                    isAutocommitAfter: isAutocommitAfter
                )
            }

            // Only apply `base_url` while keeping a baton open; autocommit and ended
            // streams never send follow-up requests against that URL.
            var postDeliveryError: Error?
            var scriptTransactionEndedWithStream = false
            if keepStreamOpen, let nextBaton {
                if let rawBaseURL {
                    do {
                        let validatedStickyURL = try client.validateStickyBaseURL(rawBaseURL)
                        activeBaton = nextBaton
                        stickyBaseURL = validatedStickyURL
                    } catch {
                        activeBaton = nil
                        stickyBaseURL = nil
                        await closeBatonBestEffort(baton: nextBaton, stickyBaseURL: previousStickyURL)
                        if startedInTransaction {
                            hasLostTransaction = true
                            postDeliveryError = Self.withRollbackNotice(error)
                        } else {
                            postDeliveryError = error
                        }
                    }
                } else {
                    activeBaton = nextBaton
                    stickyBaseURL = previousStickyURL
                }
            } else {
                activeBaton = nil
                stickyBaseURL = nil
                if mightStayInTransaction, let endedBaton = nextBaton {
                    let closeStickyURL = rawBaseURL.flatMap { try? client.validateStickyBaseURL($0) } ?? previousStickyURL
                    await closeBatonBestEffort(baton: endedBaton, stickyBaseURL: closeStickyURL)
                }
                if keepStreamOpen, startedInTransaction {
                    hasLostTransaction = true
                    postDeliveryError = Self.lostTransactionBlockedError()
                } else if keepStreamOpen {
                    // A transaction the script opened went with the stream.
                    // sqld drops the stream's database connection when it
                    // hands back no baton (`close_db` and `Guard::release` in
                    // https://github.com/tursodatabase/libsql/blob/libsql-server-v0.24.33/libsql-server/src/hrana/http/stream.rs),
                    // so no later request can commit that transaction and the
                    // next statement starts on a new stream. Nothing the user
                    // runs next can land in it, so the connection is not
                    // blocked; the error only says the transaction is gone.
                    scriptTransactionEndedWithStream = true
                    postDeliveryError = Self.scriptTransactionEndedWithStreamError()
                }
            }
            if outcome == .priorTransactionLost {
                hasLostTransaction = true
            }

            guard let outcomeOfFirstRequest = response.results.first else {
                if let postDeliveryError {
                    continuation.finish(throwing: postDeliveryError)
                } else {
                    continuation.finish()
                }
                return
            }
            if outcomeOfFirstRequest.type == "error", let err = outcomeOfFirstRequest.error {
                let mapped = LibSQLHTTPClient.mapHranaError(err)
                let droppedStream = LibSQLHTTPClient.isStreamError(code: err.code, message: err.message)
                if droppedStream {
                    activeBaton = nil
                    stickyBaseURL = nil
                }
                if startedInTransaction && (droppedStream || activeBaton == nil) {
                    hasLostTransaction = true
                    continuation.finish(throwing: Self.withRollbackNotice(mapped))
                    return
                }
                continuation.finish(throwing: mapped)
                return
            }

            switch outcomeOfFirstRequest.response {
            case .execute(let result):
                let completed = await Self.yieldExecuteResult(
                    result,
                    duration: clock.now - started,
                    continuation: continuation
                )
                if !completed { return }
            case .batch(let batchResult):
                // Probe steps sit at the odd indices and never reach the caller.
                let stepStride = probesTransaction ? 2 : 1
                let count = max(batchResult.step_results.count, batchResult.step_errors.count)
                for idx in stride(from: 0, to: count, by: stepStride) {
                    if Task.isCancelled {
                        continuation.finish(throwing: DriverError.cancelled)
                        return
                    }
                    if idx < batchResult.step_errors.count, let err = batchResult.step_errors[idx] {
                        let mapped = LibSQLHTTPClient.mapHranaError(err)
                        if hasLostTransaction {
                            continuation.finish(throwing: Self.withRollbackNotice(mapped))
                        } else if outcome == .scriptTransactionRolledBack {
                            continuation.finish(throwing: Self.appending(Self.scriptTransactionRolledBackNotice, to: mapped))
                        } else if scriptTransactionEndedWithStream {
                            continuation.finish(throwing: Self.appending(Self.scriptTransactionEndedWithStreamNotice, to: mapped))
                        } else {
                            continuation.finish(throwing: mapped)
                        }
                        return
                    }
                    if idx < batchResult.step_results.count, let res = batchResult.step_results[idx] {
                        let completed = await Self.yieldExecuteResult(
                            res,
                            duration: clock.now - started,
                            continuation: continuation
                        )
                        if !completed { return }
                    }
                }
            case .getAutocommit, .close, nil:
                break
            }
            if let postDeliveryError {
                continuation.finish(throwing: postDeliveryError)
            } else {
                continuation.finish()
            }
        } catch let streamError as LibSQLWrappedStreamError {
            // Stream is expired or invalid on the server; clear without sending close.
            activeBaton = nil
            stickyBaseURL = nil
            if startedInTransaction {
                hasLostTransaction = true
                continuation.finish(throwing: Self.withRollbackNotice(streamError.underlying))
            } else {
                continuation.finish(throwing: streamError.underlying)
            }
        } catch {
            // Drop and close any open baton on transport, cancellation, or unknown failures so
            // server-side transaction locks are released promptly instead of timing out.
            if activeBaton == previousBaton, let baton = previousBaton {
                activeBaton = nil
                stickyBaseURL = nil
                // Stop can come after the server has saved, too.
                let isUnknown = switch error as? DriverError {
                case .cancelled: effect == .writes
                case let lost: lost?.isWriteOutcomeUnknown == true
                }
                // Then nothing is left to roll back, unless the statements
                // would have left a transaction open for the next ones.
                var model = LibSQLTransactionModel(inTransaction: true)
                _ = model.simulatedProbeResults(for: statements)
                hasLostTransaction = !isUnknown || model.inTransaction
                await closeBatonBestEffort(baton: baton, stickyBaseURL: previousStickyURL)
                continuation.finish(throwing: isUnknown ? DriverError.writeOutcomeUnknown : Self.withRollbackNotice(error))
                return
            }
            continuation.finish(throwing: error)
        }
    }

    /// A script as one batch in which each statement runs only if the one
    /// before it succeeded. With `probesTransaction`, statement `i` is step
    /// `2i` and the probe before it is step `2i - 1`: `SELECT 1` under "the
    /// previous statement succeeded and the connection is in autocommit",
    /// whose result is never shown (`LibSQLProbeResult`).
    private static func scriptBatch(_ statements: [String], probesTransaction: Bool) -> HranaBatch {
        var steps: [HranaBatchStep] = []
        for (index, statement) in statements.enumerated() {
            let previousStatementStep = steps.count - 1
            if index > 0, probesTransaction {
                steps.append(HranaBatchStep(
                    condition: .and([.ok(step: previousStatementStep), .isAutocommit]),
                    stmt: HranaStatement(sql: "SELECT 1", args: nil, want_rows: false)
                ))
            }
            steps.append(HranaBatchStep(
                condition: index == 0 ? nil : .ok(step: previousStatementStep),
                stmt: HranaStatement(sql: statement, args: nil, want_rows: true)
            ))
        }
        return HranaBatch(steps: steps)
    }

    /// The index, among the script's statements, of the first that failed.
    private static func firstFailedStatement(_ result: HranaBatchResult, probesTransaction: Bool) -> Int? {
        let stepStride = probesTransaction ? 2 : 1
        for step in stride(from: 0, to: result.step_errors.count, by: stepStride) where result.step_errors[step] != nil {
            return step / stepStride
        }
        return nil
    }

    /// What the probe before each statement after the first reported.
    private static func probeResults(_ result: HranaBatchResult, statementCount: Int) -> [LibSQLProbeResult] {
        guard statementCount > 1 else { return [] }
        return (1..<statementCount).map { statement in
            let step = 2 * statement - 1
            if step < result.step_errors.count, result.step_errors[step] != nil { return .failed }
            guard step < result.step_results.count else { return .failed }
            return result.step_results[step] != nil ? .ran : .skipped
        }
    }

    /// Asks for the autocommit flag on the stream `baton` names, and returns
    /// the baton and base URL the answer hands on. A nil baton means the
    /// stream is gone; a nil flag means the server did not say.
    private func askAutocommit(
        baton: String, rawBaseURL: String?, fallbackStickyURL: URL?
    ) async -> (baton: String?, rawBaseURL: String?, isAutocommit: Bool?) {
        let stickyURL: URL?
        if let rawBaseURL {
            // Left for the caller, which refuses the URL and closes the stream.
            guard let validated = try? client.validateStickyBaseURL(rawBaseURL) else {
                return (baton, rawBaseURL, nil)
            }
            stickyURL = validated
        } else {
            stickyURL = fallbackStickyURL
        }
        do {
            let response = try await client.executePipeline(
                [.getAutocommit], baton: baton, stickyBaseURL: stickyURL, effect: .undoneWhenLost
            )
            var isAutocommit: Bool?
            if case .getAutocommit(let value)? = response.results.first?.response {
                isAutocommit = value
            }
            return (response.baton.flatMap { $0.isEmpty ? nil : $0 }, response.base_url ?? rawBaseURL, isAutocommit)
        } catch {
            await closeBatonBestEffort(baton: baton, stickyBaseURL: stickyURL)
            return (nil, nil, nil)
        }
    }

    private func closeBatonBestEffort(baton: String, stickyBaseURL: URL?) async {
        guard !baton.isEmpty else { return }
        _ = try? await client.executePipeline(
            [.close],
            baton: baton,
            stickyBaseURL: stickyBaseURL,
            effect: .undoneWhenLost,
            timeoutOverride: 5,
            ignoreTaskCancellation: true
        )
    }

    /// Hrana v3 HTTP pipeline buffers and decodes each response body in memory
    /// (bounded by `LibSQLHTTPClient.maxResponseBytes`) before yielding rows to
    /// callers in `batchSize` chunks so UI/stream consumers process incremental batches.
    private static func yieldExecuteResult(
        _ result: HranaExecuteResult,
        duration: Duration,
        continuation: AsyncThrowingStream<ResultEvent, Error>.Continuation
    ) async -> Bool {
        let columnCount = result.cols.count
        if columnCount > 0 {
            let metas = result.cols.enumerated().map { idx, col in
                ColumnMeta(
                    name: col.name ?? "col\(idx)",
                    declaredType: col.decltype ?? ""
                )
            }
            continuation.yield(.columns(metas))

            for start in stride(from: 0, to: result.rows.count, by: batchSize) {
                if Task.isCancelled {
                    continuation.finish(throwing: DriverError.cancelled)
                    return false
                }
                let end = min(start + batchSize, result.rows.count)
                let batch = result.rows[start..<end].map { row in
                    row.map { $0.toBerryValue() }
                }
                continuation.yield(.rows(batch))
                await Task.yield()
            }
        }

        // Nil when the server left the count out, which is not a count of 0.
        let affected: Int64? = columnCount == 0 ? result.affected_row_count : nil
        continuation.yield(.complete(QueryStats(rowsAffected: affected, duration: duration)))
        return true
    }

    /// A request with a baton is never sent again: a baton is good for one
    /// request
    /// (https://github.com/tursodatabase/libsql/blob/main/docs/HRANA_3_SPEC.md,
    /// "Execute a pipeline of requests"). A BEGIN alone can be, because the
    /// transaction of a stream whose baton never arrived saves nothing. A
    /// WITH can lead an INSERT and a PRAGMA can change a setting, so neither
    /// counts as a read.
    ///
    /// In a transaction, what ends it can save: a COMMIT, the RELEASE of the
    /// savepoint that opened it
    /// (https://www.sqlite.org/lang_savepoint.html), and any statement after
    /// a ROLLBACK.
    private static func effect(of statements: [String], inTransaction: Bool) -> HTTPRequestEffect {
        let words = Set(statements.map { LibSQLSQLLexer.leadingKeywords(of: $0, maxCount: 1).first ?? "" })
        if inTransaction {
            return words.isDisjoint(with: ["COMMIT", "END", "RELEASE"]) && !statements.dropLast().contains(where: isFullRollback)
                ? .undoneWhenLost : .writes
        }
        return words.isSubset(of: ["SELECT", "VALUES", "EXPLAIN", "BEGIN"]) ? .reads : .writes
    }

    private static func mayStartTransaction(_ statements: [String]) -> Bool {
        for statement in statements {
            guard let first = LibSQLSQLLexer.leadingKeywords(of: statement, maxCount: 1).first else {
                continue
            }
            if first == "BEGIN" || first == "SAVEPOINT" {
                return true
            }
        }
        return false
    }

    private static func isFullRollback(_ statement: String) -> Bool {
        let words = LibSQLSQLLexer.leadingKeywords(of: statement, maxCount: 3)
        guard words.first == "ROLLBACK" else { return false }
        let second = words.count > 1 ? words[1] : ""
        let third = words.count > 2 ? words[2] : ""
        return !(second == "TO" || (second == "TRANSACTION" && third == "TO"))
    }

    private static func lostTransactionBlockedError() -> DriverError {
        .queryFailed(
            message: "Current libSQL transaction was rolled back after the stream ended; execute ROLLBACK before running more statements.",
            code: nil
        )
    }

    private static let scriptTransactionRolledBackNotice =
        "The error rolled back the transaction this script opened; no transaction is open."

    private static let scriptTransactionEndedWithStreamNotice =
        "The transaction this script opened was rolled back because the server ended the stream."

    private static func scriptTransactionEndedWithStreamError() -> DriverError {
        .queryFailed(message: scriptTransactionEndedWithStreamNotice, code: nil)
    }

    /// `error` with `notice` after its own words, keeping its kind where the
    /// driver maps a step error to it.
    private static func appending(_ notice: String, to error: DriverError) -> DriverError {
        switch error {
        case .queryFailed(let message, let code, let fields):
            return .queryFailed(message: "\(message) \(notice)", code: code, fields: fields)
        case .connectionFailed(let detail):
            return .connectionFailed("\(detail) \(notice)")
        default:
            return .queryFailed(message: "\(error.detail) \(notice)", code: nil)
        }
    }

    private static func withRollbackNotice(_ error: Error) -> DriverError {
        let notice = "The active libSQL transaction was rolled back; execute ROLLBACK to reset the transaction."
        if let driverError = error as? DriverError {
            switch driverError {
            case .queryFailed(let message, let code, let fields):
                if message.localizedCaseInsensitiveContains("rolled back") {
                    return .queryFailed(message: "\(message) Execute ROLLBACK to reset the transaction.", code: code, fields: fields)
                }
                return .queryFailed(message: "\(message) \(notice)", code: code, fields: fields)
            case .connectionLost(let detail):
                return .connectionLost("\(detail) \(notice)")
            case .connectionFailed(let detail):
                return .connectionFailed("\(detail) \(notice)")
            case .cancelled:
                return .queryFailed(message: "Query cancelled. \(notice)", code: nil)
            case .unsupported(let detail):
                return .unsupported("\(detail) \(notice)")
            case .notConnected, .passwordMasked, .sshHostKeyChanged, .sshHostKeyUnknown, .sshHostKeyRevoked,
                 .sshPasswordExpired, .sshLegacyAlgorithmsRequired, .readOnlyUnavailable,
                 .databaseChanged, .commitRolledBack, .changeRunning, .transactionUndone, .notSent, .refusedReadOnly:
                return .queryFailed(message: "\(driverError.detail) \(notice)", code: nil)
            }
        }
        return .queryFailed(message: "\(error.localizedDescription) \(notice)", code: nil)
    }
}

enum LibSQLSQLLexer {
    /// Splits SQL text on semicolons at top level, respecting strings, quoted identifiers,
    /// SQLite comments (`--` and non-nested `/* ... */`), and `BEGIN ... END` / `CASE ... END` blocks.
    static func splitStatements(_ sql: String) -> [String] {
        let bytes = Array(sql.utf8)
        var results: [String] = []
        var statementStart = 0
        var i = 0
        var beginDepth = 0
        var expectingTriggerBody = false

        func appendSlice(upTo end: Int) {
            let sliceBytes = Array(bytes[statementStart..<end])
            let chunk = String(decoding: sliceBytes, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !chunk.isEmpty {
                results.append(chunk)
            }
            statementStart = end + 1
            beginDepth = 0
            expectingTriggerBody = false
        }

        while i < bytes.count {
            let byte = bytes[i]
            if byte == UInt8(ascii: "-") && i + 1 < bytes.count && bytes[i + 1] == UInt8(ascii: "-") {
                i += 2
                while i < bytes.count && bytes[i] != UInt8(ascii: "\n") { i += 1 }
            } else if byte == UInt8(ascii: "/") && i + 1 < bytes.count && bytes[i + 1] == UInt8(ascii: "*") {
                i += 2
                while i + 1 < bytes.count && !(bytes[i] == UInt8(ascii: "*") && bytes[i + 1] == UInt8(ascii: "/")) {
                    i += 1
                }
                i = min(i + 2, bytes.count)
            } else if byte == UInt8(ascii: "'") || byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "`") {
                i = skipQuoted(bytes, from: i, quote: byte)
            } else if byte == UInt8(ascii: "[") {
                i += 1
                while i < bytes.count && bytes[i] != UInt8(ascii: "]") { i += 1 }
                if i < bytes.count { i += 1 }
            } else if isIdentifierStart(byte) {
                let start = i
                i += 1
                while i < bytes.count && isIdentifierContinue(bytes[i]) { i += 1 }
                let word = String(decoding: bytes[start..<i], as: UTF8.self).uppercased()
                if word == "TRIGGER" {
                    expectingTriggerBody = true
                } else if (word == "BEGIN" || word == "CASE") && expectingTriggerBody {
                    beginDepth += 1
                } else if word == "END" && beginDepth > 0 {
                    beginDepth -= 1
                }
            } else if byte == UInt8(ascii: ";") && beginDepth == 0 {
                appendSlice(upTo: i)
                i += 1
            } else {
                i += 1
            }
        }

        if statementStart < bytes.count {
            let tail = String(decoding: Array(bytes[statementStart..<bytes.count]), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                results.append(tail)
            }
        }
        return results
    }

    static func leadingKeywords(of sql: String, maxCount: Int) -> [String] {
        let bytes = Array(sql.utf8)
        var words: [String] = []
        var i = 0
        while i < bytes.count && words.count < maxCount {
            let b = bytes[i]
            if b == UInt8(ascii: " ") || b == UInt8(ascii: "\t")
                || b == UInt8(ascii: "\n") || b == UInt8(ascii: "\r") {
                i += 1
            } else if b == UInt8(ascii: "-") && i + 1 < bytes.count && bytes[i + 1] == UInt8(ascii: "-") {
                i += 2
                while i < bytes.count && bytes[i] != UInt8(ascii: "\n") { i += 1 }
            } else if b == UInt8(ascii: "/") && i + 1 < bytes.count && bytes[i + 1] == UInt8(ascii: "*") {
                i += 2
                while i + 1 < bytes.count && !(bytes[i] == UInt8(ascii: "*") && bytes[i + 1] == UInt8(ascii: "/")) {
                    i += 1
                }
                i = min(i + 2, bytes.count)
            } else if isIdentifierStart(b) {
                let start = i
                i += 1
                while i < bytes.count && isIdentifierContinue(bytes[i]) { i += 1 }
                words.append(String(decoding: bytes[start..<i], as: UTF8.self).uppercased())
            } else {
                break
            }
        }
        return words
    }

    private static func skipQuoted(_ bytes: [UInt8], from start: Int, quote: UInt8) -> Int {
        var i = start + 1
        while i < bytes.count {
            if bytes[i] == quote {
                if i + 1 < bytes.count && bytes[i + 1] == quote {
                    i += 2
                } else {
                    return i + 1
                }
            } else {
                i += 1
            }
        }
        return bytes.count
    }

    private static func isIdentifierStart(_ byte: UInt8) -> Bool {
        (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
            || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
            || byte == UInt8(ascii: "_")
    }

    private static func isIdentifierContinue(_ byte: UInt8) -> Bool {
        isIdentifierStart(byte) || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
    }
}
