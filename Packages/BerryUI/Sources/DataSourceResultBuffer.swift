import BerryCore
import BerryDataSourceKit
import BerryDriverKit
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
    /// Why the last read failed that did.
    private var lastFailure: QueryFailure?
    var failure: QueryFailure? {
        guard case .failed = state else { return nil }
        return lastFailure
    }

    /// A read made while the documents of an earlier one stay on screen.
    enum Page: Equatable {
        case none
        /// `isNext` adds to `items`; otherwise what is read takes their place.
        case loading(isNext: Bool)
        case stopped(isNext: Bool)
        case failed(QueryFailure, isNext: Bool)
    }

    private(set) var page: Page = .none
    /// Whether a read is under way, of either kind.
    var isReading: Bool {
        if case .loading = page { return true }
        return state == .running
    }

    /// How many reads were started. Within one read `items` only grows at its
    /// end.
    @ObservationIgnored private(set) var readCount = 0

    private var task: Task<Void, Never>?

    public init() {}

    public var itemCount: Int { items.count }

    /// `ended` runs once the read is complete or has failed, and not when it
    /// was stopped or another one took its place.
    public func consume(
        _ stream: AsyncThrowingStream<DataSourceEvent, Error>, ended: (@MainActor @Sendable () -> Void)? = nil
    ) {
        task?.cancel()
        readCount += 1
        columns = []
        items = []
        stats = nil
        state = .running
        page = .none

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
                ended?()
            } catch let error as DataSourceError where isCancellation(error) {
                guard !Task.isCancelled else { return }
                self?.state = .cancelled
            } catch {
                guard !Task.isCancelled else { return }
                self?.lastFailure = Self.failure(error)
                self?.state = .failed(error.localizedDescription)
                ended?()
            }
        }
    }

    /// Reads the documents after `items`, or `items` anew. What is there stays
    /// until all of the page has arrived, and for good when it does not: a
    /// page is taken whole or not at all, so it can be asked for again.
    /// `ended` is as in `consume`.
    func readPage(
        _ stream: AsyncThrowingStream<DataSourceEvent, Error>, isNext: Bool, ended: @escaping @MainActor @Sendable () -> Void
    ) {
        task?.cancel()
        page = .loading(isNext: isNext)
        task = Task { [weak self] in
            var documents: [BerryDocument] = []
            var statistics: DataSourceStats?
            do {
                for try await event in stream {
                    switch event {
                    case .items(let batch): documents.append(contentsOf: batch)
                    case .complete(let stats): statistics = stats
                    }
                }
                guard !Task.isCancelled else { return }
                self?.take(documents, statistics, isNext: isNext)
                ended()
            } catch {
                guard !Task.isCancelled else { return }
                self?.pageFailed(error, isNext: isNext)
                ended()
            }
        }
    }

    private func take(_ documents: [BerryDocument], _ statistics: DataSourceStats?, isNext: Bool) {
        if isNext {
            let known = Set(columns)
            columns += Self.unionKeys(documents).filter { !known.contains($0) }
            items.append(contentsOf: documents)
        } else {
            readCount += 1
            columns = Self.unionKeys(documents)
            items = documents
        }
        stats = statistics
        state = .complete
        page = .none
    }

    private func pageFailed(_ error: any Error, isNext: Bool) {
        if let error = error as? DataSourceError, isCancellation(error) {
            page = .stopped(isNext: isNext)
            return
        }
        page = .failed(Self.failure(error), isNext: isNext)
    }

    /// What `ReopenableConnection` says of a loss is about the connection,
    /// which comes back by itself.
    private static func failure(_ error: any Error) -> QueryFailure {
        guard !(error is DriverError) else { return QueryFailure(error) }
        return QueryFailure(message: error.localizedDescription, isConnectionLost: DataSourceError.isConnectionLost(error))
    }

    /// Forgets a page that did not arrive.
    func dismissPage() { page = .none }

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
        lastFailure = QueryFailure(message: message, isConnectionLost: isConnectionLost)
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
        if case .loading(let isNext) = page { page = .stopped(isNext: isNext) }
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
