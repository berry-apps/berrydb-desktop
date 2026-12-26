import BerryCore
import Foundation

/// Reads what a session's statements add to query history.
///
/// `QueryService.historySink` is process-wide, and every `WorkspaceViewModel`
/// another suite creates replaces it, so a statement missing from a sink
/// proves nothing by itself. A control statement runs before and after the
/// measured work; only an attempt that recorded both counts.
@MainActor
enum HistoryRecorder {
    struct SinkKeptBeingReplaced: Error {}

    /// Passes every statement on to the sink it stands in for, so a suite
    /// running at the same time loses nothing.
    private final class Sink: QueryHistorySink, @unchecked Sendable {
        private let lock = NSLock()
        private var statements: [ExecutedStatement] = []
        private let next: (any QueryHistorySink)?

        init(next: (any QueryHistorySink)?) { self.next = next }

        func record(_ statement: ExecutedStatement) {
            lock.withLock { statements.append(statement) }
            next?.record(statement)
        }

        func transactionEnded(sessionID: UUID, isSaved: Bool) {
            next?.transactionEnded(sessionID: sessionID, isSaved: isSaved)
        }

        func transactionEndedUnknown(sessionID: UUID) { next?.transactionEndedUnknown(sessionID: sessionID) }

        func sql(profileID: UUID?) -> [String] {
            lock.withLock { statements.filter { $0.profileID == profileID }.map(\.sql) }
        }

        /// Puts the previous sink back unless another suite set its own.
        func uninstall() {
            if (QueryService.historySink as? Sink) === self { QueryService.historySink = next }
        }
    }

    static func statements(
        of session: Session, control: String, during work: () async throws -> Void
    ) async throws -> [String] {
        for _ in 0..<50 {
            let sink = Sink(next: QueryService.historySink)
            QueryService.historySink = sink
            for try await _ in QueryService.execute(control, on: session, autoLimit: nil) {}
            try await work()
            for try await _ in QueryService.execute(control, on: session, autoLimit: nil) {}
            sink.uninstall()
            let recorded = sink.sql(profileID: session.profileID)
            if recorded.filter({ $0 == control }).count == 2 { return recorded }
        }
        throw SinkKeptBeingReplaced()
    }
}
