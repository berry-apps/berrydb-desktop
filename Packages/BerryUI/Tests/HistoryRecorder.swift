@testable import BerryCore
import Foundation
import Testing

/// Reads what a session's statements add to query history.
///
/// A control statement runs before and after the measured work, so that a
/// statement that is missing was not recorded.
enum HistoryRecorder {
    private final class Sink: QueryHistorySink, @unchecked Sendable {
        private let lock = NSLock()
        private var statements: [ExecutedStatement] = []

        func record(_ statement: ExecutedStatement) {
            lock.withLock { statements.append(statement) }
        }

        func sql(profileID: UUID?) -> [String] {
            lock.withLock { statements.filter { $0.profileID == profileID }.map(\.sql) }
        }
    }

    @MainActor static func statements(
        of session: Session, control: String, during work: () async throws -> Void
    ) async throws -> [String] {
        let sink = Sink()
        try await QueryService.$historySinkOfTask.withValue(sink) {
            for try await _ in QueryService.execute(control, on: session, autoLimit: nil) {}
            try await work()
            for try await _ in QueryService.execute(control, on: session, autoLimit: nil) {}
        }
        let recorded = sink.sql(profileID: session.profileID)
        try #require(recorded.filter { $0 == control }.count == 2)
        return recorded
    }
}
