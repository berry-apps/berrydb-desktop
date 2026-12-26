import BerryCore
import BerryDataSourceKit
import Foundation
import Observation

/// Result buffer for `DocumentGridView` — the `DataSourceEvent` analogue of
/// `ResultBuffer` (BerryCore): drains the driver's
/// batched stream (500-1000 items) one MainActor hop per batch.
@MainActor
@Observable
public final class DataSourceResultBuffer {
    public enum State: Equatable, Sendable {
        case running
        case complete
        case cancelled
        case failed(String)
    }

    /// Union of top-level `.object` keys seen in the FIRST non-empty batch
    /// only — a later batch introducing a new key outside that set is a
    /// known, documented gap (same shape as the DynamoDB driver's own
 /// column-union limitation), not solved here.
    public private(set) var columns: [String] = []
    public private(set) var items: [BerryDocument] = []
    public private(set) var stats: DataSourceStats?
    public private(set) var state: State = .running
    private var isConnectionLost = false
    var failure: QueryFailure? {
        guard case .failed(let message) = state else { return nil }
        return QueryFailure(message: message, isConnectionLost: isConnectionLost)
    }

    /// How many reads were started. Within one read `items` only grows at its
    /// end.
    @ObservationIgnored private(set) var readCount = 0

    private var task: Task<Void, Never>?

    public init() {}

    public var itemCount: Int { items.count }

    public func consume(_ stream: AsyncThrowingStream<DataSourceEvent, Error>) {
        task?.cancel()
        readCount += 1
        columns = []
        items = []
        stats = nil
        state = .running

        task = Task { [weak self] in
            do {
                for try await event in stream {
                    guard let self, !Task.isCancelled else { return }
                    switch event {
                    case .items(let batch):
                        if self.columns.isEmpty { self.columns = Self.unionKeys(batch) }
                        self.items.append(contentsOf: batch)
                    case .complete(let stats):
                        self.stats = stats
                    }
                }
                // The stream of a cancelled task ends without an error, as a
                // finished one does. `cancel` or the `consume` that replaced
                // this read has already set the state.
                guard !Task.isCancelled else { return }
                self?.state = .complete
            } catch let error as DataSourceError where isCancellation(error) {
                guard !Task.isCancelled else { return }
                self?.state = .cancelled
            } catch {
                guard !Task.isCancelled else { return }
                self?.isConnectionLost = DataSourceError.isConnectionLost(error)
                self?.state = .failed(error.localizedDescription)
            }
        }
    }

    /// Shows in one row how the writes of a statement ended, as mongosh does.
    /// In one step, so that a Stop cannot make a finished write look
    /// cancelled.
    func show(_ batch: DataSourceBatchOutcome, of total: Int) {
        var fields: [(String, BerryDocument)] = [("count", .int(Int64(batch.succeeded)))]
        switch batch.outcome {
        case .failed(let message): return fail(message, isConnectionLost: batch.isConnectionLost)
        case .succeeded: fields.insert(("acknowledged", .bool(true)), at: 0)
        case .cancelled:
            fields.insert(contentsOf: [("acknowledged", .bool(false)), ("cancelled", .bool(true))], at: 0)
            fields.append(("total", .int(Int64(total))))
        }
        columns = fields.map(\.0)
        items = [.object(fields)]
        stats = DataSourceStats(itemsReturned: 1, duration: .zero)
        state = .complete
    }

    func fail(_ message: String, isConnectionLost: Bool = false) {
        self.isConnectionLost = isConnectionLost
        columns = []
        items = []
        stats = nil
        state = .failed(message)
    }

    public func cancel() {
        // Without a stream the result waits for a write, and what becomes of
        // that is not known yet.
        guard let task else { return }
        task.cancel()
        // As in `ResultBuffer`: with the statistics here, it has ended.
        if state == .running { state = stats == nil ? .cancelled : .complete }
    }

    /// Awaits stream completion — tests drive `run()` deterministically
    /// instead of racing the MainActor hops (mirrors `ResultBuffer`).
    public func waitUntilFinished() async {
        await task?.value
    }

    private static func unionKeys(_ documents: [BerryDocument]) -> [String] {
        var ordered: [String] = []
        var seen: Set<String> = []
        for document in documents {
            guard case .object(let fields) = document else { continue }
            for (key, _) in fields where !seen.contains(key) {
                seen.insert(key)
                ordered.append(key)
            }
        }
        return ordered
    }
}

extension DataSourceError {
    static func isConnectionLost(_ error: any Error) -> Bool {
        switch error as? DataSourceError {
        case .connectionLost, .connectionFailed, .notConnected: true
        default: false
        }
    }
}

private func isCancellation(_ error: DataSourceError) -> Bool {
    if case .cancelled = error { return true }
    return false
}
