import Foundation
import Synchronization

/// The history of a statement that runs many times in one go, such as one in
/// the batch before a `GO 500`. All rounds that succeeded are one entry, with
/// the time and the rows of all of them, and any other round has its own. The
/// history keeps a limited number of entries for each connection, so an entry
/// for each round could push out everything else.
public final class RepeatedRounds: QueryHistorySink, @unchecked Sendable {
    private let next: any QueryHistorySink
    private let expected: Int
    private let lock = NSLock()
    private var succeeded: ExecutedStatement?
    private var count = 0
    private var isFinished = false

    /// The statement in the text of an entry, and how many rounds the entry
    /// stands for. Nil for a statement that ran once.
    public static func rounds(in text: String) -> (statement: String, count: Int)? {
        guard let mark = text.range(of: "\nGO ", options: .backwards), let count = Int(text[mark.upperBound...]), count > 1
        else { return nil }
        return (String(text[..<mark.lowerBound]), count)
    }

    /// - Parameter count: how often the statement runs when nothing stops it.
    init(_ count: Int, into next: any QueryHistorySink) {
        expected = count
        self.next = next
    }

    public func record(_ round: ExecutedStatement) {
        let entries: [ExecutedStatement] = lock.withLock {
            // The entry of a stopped round can come after the run has ended.
            guard !isFinished else { return [round] }
            guard round.status == .success else { return taken() + [round] }
            if let all = succeeded { succeeded = Self.sum(all, round) } else { succeeded = round }
            count += 1
            return count == expected ? taken() : []
        }
        for entry in entries { next.record(entry) }
    }

    public func transactionEnded(sessionID: UUID, isSaved: Bool) {
        settle(isSaved: isSaved)
        next.transactionEnded(sessionID: sessionID, isSaved: isSaved)
    }

    public func transactionEndedUnknown(sessionID: UUID) {
        settle(isSaved: nil)
        next.transactionEndedUnknown(sessionID: sessionID)
    }

    /// The transaction that the rounds left open has ended, with nil when
    /// nothing tells how. Rounds of which some were saved before can have
    /// left one open too.
    fileprivate func settle(isSaved: Bool?) {
        lock.withLock {
            guard let all = succeeded, all.transaction == .open || isSaved == true && all.transaction == .saved else { return }
            var end: ExecutedStatement.Transaction?
            if let isSaved { end = isSaved ? .saved : .undone }
            succeeded = all.with(transaction: end, settledAt: Date())
        }
    }

    /// Records the rounds that succeeded when the run ended before the last.
    func finish() {
        let entries: [ExecutedStatement] = lock.withLock {
            isFinished = true
            return taken()
        }
        for entry in entries { next.record(entry) }
    }

    private func taken() -> [ExecutedStatement] {
        defer { (succeeded, count) = (nil, 0) }
        guard let succeeded else { return [] }
        // With its count, the entry can be run again as it is written.
        return [count == 1 ? succeeded : succeeded.with(sql: "\(succeeded.sql)\nGO \(count)", transaction: succeeded.transaction)]
    }

    /// `text` as it was sent, without the count that `taken` writes after it.
    static func statement(of text: String) -> String {
        text.range(of: #"\nGO [0-9]+$"#, options: .regularExpression).map { String(text[..<$0.lowerBound]) } ?? text
    }

    private static func sum(_ all: ExecutedStatement, _ round: ExecutedStatement) -> ExecutedStatement {
        var rows = all.rowCount
        if let more = round.rowCount { rows = (rows ?? 0) + more }
        return ExecutedStatement(
            profileID: all.profileID, sql: all.sql, startedAt: all.startedAt, duration: all.duration + round.duration,
            status: all.status, rowCount: rows, errorMessage: nil,
            database: all.database == round.database ? all.database : nil, sessionID: all.sessionID,
            transaction: lasting(all.transaction, round.transaction), settledAt: all.settledAt
        )
    }

    /// What one round saved stays, whatever becomes of the others.
    private static func lasting(
        _ one: ExecutedStatement.Transaction?, _ other: ExecutedStatement.Transaction?
    ) -> ExecutedStatement.Transaction? {
        if one == .saved || other == .saved { return .saved }
        if one == .open || other == .open { return .open }
        return one ?? other
    }
}

/// The repeated statements of one run. A statement such as COMMIT ends the
/// transaction of the others in its batch while their rounds are still held,
/// so the end is told to all of them and not to the history alone.
public final class RepeatedRun: QueryHistorySink {
    private let next: any QueryHistorySink
    private let statements = Mutex<[RepeatedRounds]>([])

    public init(into next: any QueryHistorySink) { self.next = next }

    /// - Parameter count: how often the statement runs when nothing stops it.
    public func rounds(_ count: Int) -> RepeatedRounds {
        let rounds = RepeatedRounds(count, into: self)
        statements.withLock { $0.append(rounds) }
        return rounds
    }

    public func record(_ statement: ExecutedStatement) { next.record(statement) }

    public func transactionEnded(sessionID: UUID, isSaved: Bool) {
        for rounds in statements.withLock({ $0 }) { rounds.settle(isSaved: isSaved) }
        next.transactionEnded(sessionID: sessionID, isSaved: isSaved)
    }

    public func transactionEndedUnknown(sessionID: UUID) {
        for rounds in statements.withLock({ $0 }) { rounds.settle(isSaved: nil) }
        next.transactionEndedUnknown(sessionID: sessionID)
    }

    /// Records what is still held, and lets go of the statements, which hold
    /// this object.
    public func finish() {
        let held = statements.withLock { statements in
            defer { statements = [] }
            return statements
        }
        for rounds in held { rounds.finish() }
    }
}

private extension ExecutedStatement {
    func with(sql: String? = nil, transaction: Transaction?, settledAt: Date? = nil) -> ExecutedStatement {
        ExecutedStatement(
            profileID: profileID, sql: sql ?? self.sql, startedAt: startedAt, duration: duration, status: status,
            rowCount: rowCount, errorMessage: errorMessage, database: database, sessionID: sessionID, transaction: transaction,
            settledAt: settledAt ?? self.settledAt
        )
    }
}
