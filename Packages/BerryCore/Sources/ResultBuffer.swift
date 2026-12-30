import BerryDriverKit
import Foundation
import Observation
import Synchronization

/// Result buffer for the grid — receives batches from the stream, the UI reads
/// by row. M0: kept in RAM (by default the grid loads
/// at most auto-LIMIT rows); spilling to disk past a threshold comes in M1.
@MainActor
@Observable
public final class ResultBuffer {
    public enum State: Equatable, Sendable {
        case running
        case complete
        case cancelled
        case failed(String)
    }

    public private(set) var columns: [ColumnMeta] = []
    public private(set) var rows: [[BerryValue]] = []
    /// Changes whenever a row can have another position than before, so that
    /// an edit begun on a row is not taken for one of the row that has its
    /// position by then.
    @ObservationIgnored public private(set) var arrangement = 0
    /// Counts up with each read and with each later change of `rows`, also
    /// one that leaves their number as it was.
    public private(set) var version = 0
    /// When the statement these rows come from ended, nil while it runs. Rows
    /// that `append` and `merge` bring later do not change it, so it is the
    /// time of the oldest.
    public private(set) var readAt: Date?
    @ObservationIgnored private let now: @MainActor () -> Date
    public private(set) var stats: QueryStats?
    /// Whether a moment is among the rows of `consume`. For a read that was
    /// stopped or still runs, since `showsTimestampsInUTC` comes with `stats`.
    @ObservationIgnored private var hasMoments = false
    public private(set) var state: State = .running
    /// What is known of the stopped statement while `state` is `.cancelled`.
    public private(set) var cancellation = ExecutedStatement.Status.cancelled
    @ObservationIgnored private var run: StatementRun?
    /// Where the statement ran.
    public var database: StatementDatabase { run?.database.withLock { $0 } ?? .unknown }
    public var hasUndoneTransaction: Bool { run?.hasUndoneTransaction.load(ordering: .relaxed) == true }
    /// True once `stop` waits for the server. A statement that is `.complete`
    /// all the same had ended before the stop reached it.
    public private(set) var isStopping = false
    /// The parts of the error while `state` is `.failed`.
    public package(set) var failure: QueryFailure?

    /// True while `append` or `refresh` reads. `state` stays `.complete` meanwhile: what
    /// is shown is a finished result, and the grid, the edits staged on it
    /// and the row inspector go on working.
    public private(set) var isAppending = false
    /// Whether a statement of `consume`, `append` or `refresh` runs, so that
    /// `cancel` stops it on the server. False while one that has a
    /// `StatementRun` waits for the connection, since a stop keeps it from
    /// being sent. A plan has no run and does not count: in a transaction it
    /// is made behind a savepoint.
    package var isStatementRunning: Bool { isAppending || state == .running && run?.isUnsent == false }
    /// Why the last `append` or `refresh` changed nothing; cleared by the
    /// next one.
    public private(set) var appendError: String?

    /// True when rows were left out because the ones before them already hold
    /// `byteLimit` bytes or are as many as the read may keep. A value is never
    /// shortened: it could then be saved, copied or exported as if it were
    /// whole.
    public private(set) var isCutShort = false

    /// The bytes the values of one read may take. The automatic row limit
    /// does not bound them: 1,000 rows with a document of a few megabytes
    /// each fill the memory of a small Mac. Rows added by `append` are not
    /// counted, since only a click asks for each page of them.
    public static let defaultByteLimit = 512 * 1024 * 1024
    private let byteLimit: Int
    @ObservationIgnored private var rowLimit: Int?

    private var task: Task<Void, Never>?
    /// The keys of rows a save added below the ones that were read. A read
    /// that goes on from its cursor can come across those rows again.
    @ObservationIgnored private var savedKeys: Set<[BerryValue]> = []
    /// The positions of the key in `columns`.
    @ObservationIgnored private var keyPositions: [Int] = []

    public init(byteLimit: Int = ResultBuffer.defaultByteLimit, now: @escaping @MainActor () -> Date = { Date() }) {
        self.byteLimit = byteLimit
        self.now = now
    }

    public var rowCount: Int { rows.count }

    /// Whether a MySQL `TIMESTAMP` is shown as a moment in UTC. All columns of
    /// that type in one result are of one kind, so any moment tells it of all.
    public var showsTimestampsInUTC: Bool { stats?.showsTimestampsInUTC ?? hasMoments }

    /// The time zones of the times without one (`QueryStats.timestampZones`).
    /// A read that was stopped does not tell them.
    public var timestampZones: Set<String> { stats?.timestampZones ?? [""] }

    /// Seed column metadata for a result that finished with ZERO rows — network
    /// drivers (Postgres/MySQL) only emit columns alongside the first row, so an
    /// empty table's SELECT arrives with no columns. The caller supplies them
    /// from the schema catalog so the grid still shows headers and can insert
 /// (empty-table editing). No-op unless the buffer completed empty.
    public func seedColumnsIfEmpty(_ metas: [ColumnMeta]) {
        guard state == .complete, columns.isEmpty, rows.isEmpty, !metas.isEmpty else { return }
        columns = metas
    }

    /// Consume the result stream. The driver already groups batches of 500–1000
 /// rows; one MainActor hop per batch — keeps 60fps.
    /// Keeps the first `rowLimit` rows, for a query that the server was not
    /// told to limit. `run` is the one `QueryService.execute` has, which hears
    /// of it once no more rows are kept, so that the server need not send
    /// them. Without one, a stopped statement counts as a read.
    public func consume(
        _ stream: AsyncThrowingStream<ResultEvent, Error>, rowLimit: Int? = nil, run: StatementRun? = nil
    ) {
        task?.cancel()
        self.run = run
        self.rowLimit = rowLimit
        columns = []
        rows = []
        arrangement += 1
        savedKeys = []
        stats = nil
        hasMoments = false
        isCutShort = false
        isAppending = false
        appendError = nil
        failure = nil
        isStopping = false
        readAt = nil
        version += 1
        state = .running

        task = Task { [weak self, byteLimit] in
            var intake = RowIntake(byteLimit: byteLimit, rowLimit: rowLimit)
            do {
                for try await event in stream {
                    guard let self, !Task.isCancelled else { return }
                    switch event {
                    case .columns(let metas):
                        // A statement/proc can return several differently-
                        // shaped result sets (e.g. SQL Server's multi-result
                        // batches) — each gets its own .columns event. Rows
                        // already buffered are from the PRIOR shape; keeping
                        // them left `rows` ragged against the new `columns`
                        // width, which crashed the grid (index out of range)
                        // the moment a row narrower than the latest column
                        // count got indexed. A same-shape .columns repeat
                        // (some drivers emit one per batch) is a no-op here,
                        // not a reset.
                        if !self.rows.isEmpty, self.columns != metas {
                            self.rows = []
                            intake = RowIntake(byteLimit: byteLimit, rowLimit: rowLimit)
                            self.isCutShort = false
                        }
                        self.columns = metas
                    case .rows(let batch):
                        if !self.hasMoments { self.hasMoments = batch.contains(where: \.hasMoment) }
                        self.rows.append(contentsOf: intake.take(batch))
                        self.isCutShort = intake.isFull
                        if intake.isFull { run?.fill() }
                    case .complete(let stats):
                        self.stats = intake.isFull ? stats.withoutResume() : stats
                    }
                }
                // The stream of a cancelled task ends without an error, as a
                // finished one does. `cancel` or the `consume` that replaced
                // this read has already set the state; writing one here would
                // show a stopped read as finished, or end the read that
                // replaced it.
                guard let self, !Task.isCancelled else { return }
                self.readAt = self.now()
                self.state = .complete
            } catch let error as DriverError where isCancellation(error) {
                guard !Task.isCancelled else { return }
                self?.markCancelled()
            } catch {
                guard !Task.isCancelled else { return }
                self?.failure = QueryFailure(error)
                self?.readAt = self?.now()
                self?.state = .failed(error.localizedDescription)
            }
        }
    }

    /// True when the read stopped at its row limit and nothing is loading.
    public var canLoadMore: Bool {
        state == .complete && !isAppending && stats?.resume != nil
    }

    /// Reads up to `limit` rows from where the result stopped. Does nothing
    /// while an earlier call is still reading: both would start at the same
    /// position and add the same rows.
    public func loadMore(on session: Session, limit: Int = QueryService.defaultAutoLimit) {
        guard canLoadMore, let cursor = stats?.resume else { return }
        append(QueryService.loadMore(cursor, on: session, limit: limit))
    }

    /// Adds the rows of `stream` below those already here, where `consume`
    /// replaces them. The rows arrive together, once the stream completes:
    /// its cursor comes last, so rows kept from a read that failed or was
    /// cancelled would be added again by the next try. Such a read changes
    /// neither the rows nor the cursor.
    public func append(_ stream: AsyncThrowingStream<ResultEvent, Error>) {
        guard state == .complete, !isAppending else { return }
        isAppending = true
        appendError = nil

        task = Task { [weak self] in
            do {
                var newColumns: [ColumnMeta]?
                var newRows: [[BerryValue]] = []
                var newStats: QueryStats?
                for try await event in stream {
                    switch event {
                    case .columns(let metas): newColumns = metas
                    case .rows(let batch): newRows.append(contentsOf: batch)
                    case .complete(let stats): newStats = stats
                    }
                }
                // A cancelled read was stopped by `cancel` or `consume`, which
                // have already set the state this result is in now.
                guard let self, !Task.isCancelled else { return }
                try self.add(newRows, columns: newColumns, stats: newStats)
                self.isAppending = false
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.isAppending = false
                if let error = error as? DriverError, isCancellation(error) { return }
                self.appendError = error.localizedDescription
            }
        }
    }

    /// Replaces the rows with those of `stream` once it completes, where
    /// `consume` empties the result first. Until then, and when the read
    /// fails or is cancelled, the rows stay as they are, and so do edits
    /// staged on them. `onReplaced` runs in the same step as the
    /// replacement, so nothing is drawn with the new rows and state that
    /// still counts the old ones. `run` is as for `consume`.
    public func refresh(
        _ stream: AsyncThrowingStream<ResultEvent, Error>, run: StatementRun? = nil,
        onReplaced: @escaping @MainActor () -> Void
    ) {
        guard state != .running, !isAppending else { return }
        isAppending = true
        appendError = nil
        let rowLimit = rowLimit.map { max($0, rowCount) }

        task = Task { [weak self, byteLimit] in
            var intake = RowIntake(byteLimit: byteLimit, rowLimit: rowLimit)
            do {
                var newColumns: [ColumnMeta]?
                var newRows: [[BerryValue]] = []
                var newStats: QueryStats?
                for try await event in stream {
                    switch event {
                    case .columns(let metas):
                        if metas != newColumns {
                            newRows = []
                            intake = RowIntake(byteLimit: byteLimit, rowLimit: rowLimit)
                        }
                        newColumns = metas
                    case .rows(let batch):
                        newRows.append(contentsOf: intake.take(batch))
                        if intake.isFull { run?.fill() }
                    case .complete(let stats): newStats = intake.isFull ? stats.withoutResume() : stats
                    }
                }
                guard let self, !Task.isCancelled else { return }
                self.isCutShort = intake.isFull
                if let newColumns { self.columns = newColumns }
                self.rows = newRows
                self.arrangement += 1
                self.version += 1
                self.readAt = self.now()
                self.savedKeys = []
                self.stats = newStats
                self.failure = nil
                self.isStopping = false
                self.state = .complete
                self.isAppending = false
                onReplaced()
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.isAppending = false
                if let error = error as? DriverError, isCancellation(error) { return }
                self.appendError = error.localizedDescription
            }
        }
    }

    /// Shows what a save changed without reading the result again: `changed`
    /// replaces rows by position, `removed` leaves rows out and `added` comes
    /// after the last row. Every row has a value for each of `columns`. In
    /// one step, so nothing is drawn with some of the changes. Does nothing
    /// while the rows are still arriving, since their positions are not final
    /// then.
    ///
    /// `key` holds the positions of the columns that tell rows apart. Loading
    /// more leaves out a row whose key was added here: its other values can
    /// come back in another form than they were sent in, or have changed
    /// since. Without a key nothing is left out.
    ///
    /// `zones` are the `QueryStats.timestampZones` that `changed` and `added`
    /// were read in.
    @discardableResult
    public func merge(
        changed: [Int: [BerryValue]], removed: Set<Int>, added: [[BerryValue]], keyedBy key: [Int] = [],
        readIn zones: Set<String> = []
    ) -> Bool {
        guard state != .running else { return false }
        var merged: [[BerryValue]] = []
        merged.reserveCapacity(rows.count + added.count)
        for (index, row) in rows.enumerated() where !removed.contains(index) {
            merged.append(changed[index] ?? row)
        }
        rows = merged + added
        version += 1
        if !zones.isEmpty { stats?.timestampZones.formUnion(zones) }
        if !removed.isEmpty { arrangement += 1 }
        if canLoadMore, !key.isEmpty {
            keyPositions = key
            savedKeys.formUnion(added.map(comparableKey(of:)))
        }
        return true
    }

    /// Leaves out each row a save already added.
    private func withoutSavedRows(_ newRows: [[BerryValue]]) -> [[BerryValue]] {
        guard !savedKeys.isEmpty else { return newRows }
        return newRows.filter { savedKeys.remove(comparableKey(of: $0)) == nil }
    }

    private func comparableKey(of row: [BerryValue]) -> [BerryValue] {
        keyPositions.map { SavedRowReader.comparable(row[$0]) }
    }

    private func add(_ newRows: [[BerryValue]], columns newColumns: [ColumnMeta]?, stats newStats: QueryStats?) throws {
        if let newColumns, newColumns != columns {
            // Columns without rows were seeded from the schema catalog. Rows
            // of another width than `columns` would crash the grid, which
            // indexes them by column.
            guard rows.isEmpty else {
                throw DriverError.queryFailed(message: "The next rows have other columns than the rows shown", code: nil)
            }
            columns = newColumns
        }
        rows.append(contentsOf: withoutSavedRows(newRows))
        version += 1
        // Totals of every row shown, since the status line describes those.
        let capacities = [stats?.consumedCapacity, newStats?.consumedCapacity].compactMap { $0 }
        var total = QueryStats(
            rowsAffected: stats?.rowsAffected,
            duration: (stats?.duration ?? .zero) + (newStats?.duration ?? .zero),
            resume: newStats?.resume,
            consumedCapacity: capacities.isEmpty ? nil : capacities.reduce(0, +),
            database: newStats?.database
        )
        total.showsTimestampsInUTC = stats?.showsTimestampsInUTC == true && newStats?.showsTimestampsInUTC == true
        total.timestampZones = (stats?.timestampZones ?? []).union(newStats?.timestampZones ?? [])
        stats = total
    }

    /// Stops the statement and waits for the server to say how it ended, at
    /// most `limit`. Leaves at once where the answer changes nothing: for a
    /// read, for a statement that was not sent, and when called again.
    public func stop(within limit: Duration = .seconds(3)) {
        guard state == .running, stats == nil, !isStopping, let run, run.stop() else { return cancel() }
        isStopping = true
        Task { [weak self] in
            try? await Task.sleep(for: limit)
            if let self, self.run === run, self.state == .running { self.cancel() }
        }
    }

    /// Stops the read in progress and leaves. Rows received by `consume` stay; an
    /// `append` or a `refresh` leaves the result as it was before it.
    public func cancel() {
        // The statistics are the last thing a statement sends. Once they are
        // here it has ended, even if its stream has not.
        if state == .running, stats != nil {
            run?.succeed()
            readAt = now()
            state = .complete
        }
        if state == .running {
            run?.leave()
            // Carried out before that, with its last rows still to be read.
            if run?.cancellation() == .success { return }
            markCancelled()
        }
        task?.cancel()
        isAppending = false
    }

    private func markCancelled() {
        cancellation = run?.cancellation() ?? .cancelled
        readAt = now()
        state = .cancelled
    }

    /// Awaits stream completion, of `append` and `refresh` too — the editor runs statements sequentially
 /// and needs to know when one finished before starting the next.
    public func waitUntilFinished() async {
        await task?.value
    }
}

/// Lets `rowLimit` rows through, and fewer when their values hold `byteLimit`
/// bytes. The row that reaches the byte limit still passes, so a single value
/// of any size can be opened. The stream is read on to its end without
/// keeping the rest: a reader that leaves cancels the statement on the
/// server, which on PostgreSQL aborts the user's open transaction. A server
/// that can end the query without that is told to (`StatementRun.fill`).
private struct RowIntake {
    let byteLimit: Int
    let rowLimit: Int?
    private var bytes = 0
    private var count = 0
    private(set) var isFull = false

    init(byteLimit: Int, rowLimit: Int?) { (self.byteLimit, self.rowLimit) = (byteLimit, rowLimit) }

    mutating func take(_ batch: [[BerryValue]]) -> ArraySlice<[BerryValue]> {
        for (index, row) in batch.enumerated() {
            guard bytes < byteLimit, count < rowLimit ?? .max else {
                isFull = true
                return batch[..<index]
            }
            count += 1
            // Numbers hold nothing outside the row, yet a read without a row
            // limit can fill the memory with them.
            bytes += row.count * MemoryLayout<BerryValue>.stride + row.payloadBytes
        }
        return batch[...]
    }
}

extension [BerryValue] {
    fileprivate var hasMoment: Bool {
        for value in self {
            if case .timestamp(_, hasTimezone: true) = value { return true }
        }
        return false
    }

    /// The bytes held outside the row itself, which only a few kinds of value
    /// have.
    var payloadBytes: Int {
        var bytes = 0
        for value in self {
            switch value {
            case .text(let text), .json(let text), .decimal(let text): bytes += text.utf8.count
            case .bytes(let data), .unknown(let data, _): bytes += data.count
            default: break
            }
        }
        return bytes
    }
}

extension QueryStats {
    /// A cursor stands after every row that was sent, so loading more from it
    /// would skip the rows that were left out.
    fileprivate func withoutResume() -> QueryStats {
        var stats = QueryStats(
            rowsAffected: rowsAffected, duration: duration, consumedCapacity: consumedCapacity, database: database,
            notices: notices
        )
        stats.showsTimestampsInUTC = showsTimestampsInUTC
        stats.timestampZones = timestampZones
        return stats
    }
}

private func isCancellation(_ error: DriverError) -> Bool {
    if case .cancelled = error { return true }
    return false
}
