import BerryDriverTestKit
import Foundation

@testable import BerryCore

/// Reads what a session's statements hand to the history sink.
///
/// `QueryService.historySink` is process-wide, and suites of other targets
/// replace it while they run, so only an attempt that recorded a control
/// statement both before and after the measured work counts.
enum RecordedHistory {
    struct SinkKeptBeingReplaced: Error {}

    private final class Sink: QueryHistorySink, @unchecked Sendable {
        private let lock = NSLock()
        private var statements: [ExecutedStatement] = []
        private let next: (any QueryHistorySink)?

        init(next: (any QueryHistorySink)?) { self.next = next }

        func record(_ statement: ExecutedStatement) {
            lock.withLock { statements.append(statement) }
            next?.record(statement)
        }

        func recorded(profileID: UUID?) -> [ExecutedStatement] {
            lock.withLock { statements.filter { $0.profileID == profileID } }
        }

        func uninstall() {
            if (QueryService.historySink as? Sink) === self { QueryService.historySink = next }
        }
    }

    /// The statements `work` recorded on `session`, which needs a profile ID
    /// of its own. `control` is a read the session's connection answers.
    /// With `count` it waits for that many, since the entry of a statement
    /// whose reader has left is made by a task that nothing waits for.
    static func statements(
        of session: Session, control: String = "SELECT 1", atLeast count: Int = 0,
        isolation: isolated (any Actor)? = #isolation, during work: () async throws -> Void
    ) async throws -> [ExecutedStatement] {
        for _ in 0..<50 {
            let sink = Sink(next: QueryService.historySink)
            QueryService.historySink = sink
            try await within { for try await _ in QueryService.execute(control, on: session, autoLimit: nil) {} }
            try await work()
            try? await until(.seconds(20)) { sink.recorded(profileID: session.profileID).count > count }
            try await within { for try await _ in QueryService.execute(control, on: session, autoLimit: nil) {} }
            sink.uninstall()
            let recorded = sink.recorded(profileID: session.profileID)
            if recorded.filter({ $0.sql == control }).count == 2 { return recorded.filter { $0.sql != control } }
        }
        throw SinkKeptBeingReplaced()
    }
}
