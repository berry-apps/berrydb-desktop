import BerryDriverKit
import Foundation
import Observation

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
    public private(set) var stats: QueryStats?
    public private(set) var state: State = .running

    private var task: Task<Void, Never>?

    public init() {}

    public var rowCount: Int { rows.count }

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
    public func consume(_ stream: AsyncThrowingStream<ResultEvent, Error>) {
        task?.cancel()
        columns = []
        rows = []
        stats = nil
        state = .running

        task = Task { [weak self] in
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
                        }
                        self.columns = metas
                    case .rows(let batch):
                        self.rows.append(contentsOf: batch)
                    case .complete(let stats):
                        self.stats = stats
                    }
                }
                // The stream of a cancelled task ends without an error, as a
                // finished one does. `cancel` or the `consume` that replaced
                // this read has already set the state; writing one here would
                // show a stopped read as finished, or end the read that
                // replaced it.
                guard !Task.isCancelled else { return }
                self?.state = .complete
            } catch let error as DriverError where isCancellation(error) {
                guard !Task.isCancelled else { return }
                self?.state = .cancelled
            } catch {
                guard !Task.isCancelled else { return }
                self?.state = .failed(error.localizedDescription)
            }
        }
    }

    public func cancel() {
        task?.cancel()
        // The statistics are the last thing a statement sends. Once they are
        // here it has ended, even if its stream has not.
        if state == .running { state = stats == nil ? .cancelled : .complete }
    }

    /// Awaits stream completion — the editor runs statements sequentially
 /// and needs to know when one finished before starting the next.
    public func waitUntilFinished() async {
        await task?.value
    }
}

private func isCancellation(_ error: DriverError) -> Bool {
    if case .cancelled = error { return true }
    return false
}
