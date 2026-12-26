import BerryDriverKit
import Foundation

/// A connection over a fixed list of rows whose `executePage` stops at the
/// row budget, for tests of code that pages without a server. It records
/// which entry point every statement came through, so a test can assert that
/// a bounded read never went to `execute`, which delivers every row.
public actor PagedConnection: PagedReading {
    /// One recorded call.
    public enum Call: Sendable, Equatable {
        case execute(String)
        /// `offset` is the row the read started at: 0 without a cursor.
        case page(String, rowBudget: Int, offset: Int)
    }

    /// Behind a lock rather than the actor, so a test reads the calls without
    /// awaiting and a call is recorded before its stream yields anything.
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [Call] = []

        var calls: [Call] { lock.withLock { entries } }
        func append(_ call: Call) { lock.withLock { entries.append(call) } }
    }

    public nonisolated let id = UUID()
    private let columns: [ColumnMeta]
    private let rows: [[BerryValue]]
    private let capacityPerRead: Double?
    private let detail: TableDetail?
    private let findsNothingAtFirst: Bool
    private let hold: (@Sendable (Call) async -> Void)?
    private nonisolated let log = Log()

    /// - Parameters:
    ///   - capacityPerRead: reported as the consumed capacity of every read.
    ///   - detail: what the introspector answers for any table; without one
    ///     it fails, as it does for every other question.
    ///   - findsNothingAtFirst: a read without a cursor ends before any row,
    ///     as one does whose filter matches nothing in the pages it was
    ///     allowed.
    ///   - hold: awaited with each call after it is recorded and before it is
    ///     answered, so a test can keep a read running.
    public init(
        columns: [String], rows: [[BerryValue]], capacityPerRead: Double? = nil, detail: TableDetail? = nil,
        findsNothingAtFirst: Bool = false, hold: (@Sendable (Call) async -> Void)? = nil
    ) {
        self.columns = columns.map { ColumnMeta(name: $0, declaredType: "") }
        self.rows = rows
        self.capacityPerRead = capacityPerRead
        self.detail = detail
        self.findsNothingAtFirst = findsNothingAtFirst
        self.hold = hold
    }

    public nonisolated var calls: [Call] { log.calls }

    public nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        read(sql, from: 0, budget: nil, call: .execute(sql))
    }

    public nonisolated func executePage(
        _ sql: String, rowBudget: Int, resume: PageCursor?
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        let offset = resume?.position as? Int ?? 0
        let budget = resume == nil && findsNothingAtFirst ? 0 : rowBudget
        return read(sql, from: offset, budget: budget, call: .page(sql, rowBudget: rowBudget, offset: offset))
    }

    private nonisolated func read(
        _ sql: String, from offset: Int, budget: Int?, call: Call
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        log.append(call)
        return AsyncThrowingStream { continuation in
            let work = Task {
                if let hold = self.hold { await hold(call) }
                let end = min(self.rows.count, offset + (budget ?? self.rows.count))
                if offset < end {
                    continuation.yield(.columns(self.columns))
                    continuation.yield(.rows(Array(self.rows[offset..<end])))
                }
                continuation.yield(.complete(QueryStats(
                    rowsAffected: RowCountStub.rowsAffected(by: sql), duration: .milliseconds(1),
                    resume: end < self.rows.count ? PageCursor(sql: sql, position: end) : nil,
                    consumedCapacity: self.capacityPerRead
                )))
                continuation.finish()
            }
            continuation.onTermination = { _ in work.cancel() }
        }
    }

    public nonisolated func cancelCurrentQuery() {}
    public func setDatabase(_ name: String) async throws {}
    public nonisolated var introspector: any Introspector { TableDetailIntrospector(detail: detail) }
    public func ping() async -> Bool { true }
    public func close() async {}
}

private struct TableDetailIntrospector: Introspector {
    let detail: TableDetail?
    private var refusal: DriverError { .unsupported("PagedConnection serves rows, not introspection") }

    func databases() async throws -> [DatabaseInfo] { throw refusal }
    func objects(in database: String?) async throws -> [SchemaObject] { throw refusal }
    func tableDetail(_ ref: TableRef) async throws -> TableDetail {
        guard let detail else { throw refusal }
        return detail
    }
    func tableStats(_ ref: TableRef) async throws -> TableStats { throw refusal }
    func ddl(of object: SchemaObject) async throws -> String { throw refusal }
}
