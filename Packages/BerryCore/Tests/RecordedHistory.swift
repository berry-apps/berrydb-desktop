import BerryDriverTestKit
import Foundation

@testable import BerryCore

/// Reads what a session's statements hand to the history sink.
///
/// The sink belongs to the task of the test, because many tests run at once.
/// A control statement runs before and after the measured work, so that a
/// statement that is missing was not recorded.
enum RecordedHistory {
    struct ControlNotRecorded: Error {}

    /// How the transactions of one session ended, true for a saved one and
    /// nil where that is not known.
    final class Ends: @unchecked Sendable {
        private let lock = NSLock()
        private var ends: [Bool?] = []
        let sessionID: UUID

        init(of session: Session) { sessionID = session.id }

        var all: [Bool?] { lock.withLock { ends } }
        func clear() { lock.withLock { ends = [] } }
        func add(_ isSaved: Bool?, of session: UUID) {
            if session == sessionID { lock.withLock { ends.append(isSaved) } }
        }
    }

    private final class Sink: QueryHistorySink, @unchecked Sendable {
        private let lock = NSLock()
        private var statements: [ExecutedStatement] = []
        private let ends: Ends?

        init(ends: Ends?) { self.ends = ends }

        func transactionEnded(sessionID: UUID, isSaved: Bool) {
            ends?.add(isSaved, of: sessionID)
        }

        func transactionEndedUnknown(sessionID: UUID) {
            ends?.add(nil, of: sessionID)
        }

        func record(_ statement: ExecutedStatement) {
            lock.withLock { statements.append(statement) }
        }

        func recorded(profileID: UUID?) -> [ExecutedStatement] {
            lock.withLock { statements.filter { $0.profileID == profileID } }
        }
    }

    /// The statements `work` recorded on `session`, which needs a profile ID
    /// of its own. `control` is a read the session's connection answers.
    /// With `count` it waits for that many, since the entry of a statement
    /// whose reader has left is made by a task that nothing waits for.
    static func statements(
        of session: Session, control: String = "SELECT 1", atLeast count: Int = 0, ends: Ends? = nil,
        isolation: isolated (any Actor)? = #isolation, during work: () async throws -> Void
    ) async throws -> [ExecutedStatement] {
        let sink = Sink(ends: ends)
        try await QueryService.$historySinkOfTask.withValue(sink) {
            _ = isolation
            try await within { for try await _ in QueryService.execute(control, on: session, autoLimit: nil) {} }
            try await work()
            try await until { sink.recorded(profileID: session.profileID).count > count }
            try await within { for try await _ in QueryService.execute(control, on: session, autoLimit: nil) {} }
        }
        let recorded = sink.recorded(profileID: session.profileID)
        guard recorded.filter({ $0.sql == control }).count == 2 else { throw ControlNotRecorded() }
        return recorded.filter { $0.sql != control }
    }
}
