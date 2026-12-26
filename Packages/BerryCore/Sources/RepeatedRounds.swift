import Foundation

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
    public init(_ count: Int, into next: any QueryHistorySink) {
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

    /// Records the rounds that succeeded when the run ended before the last.
    public func finish() {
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
        return [count == 1 ? succeeded : succeeded.with(sql: "\(succeeded.sql)\nGO \(count)")]
    }

    private static func sum(_ all: ExecutedStatement, _ round: ExecutedStatement) -> ExecutedStatement {
        var rows = all.rowCount
        if let more = round.rowCount { rows = (rows ?? 0) + more }
        return ExecutedStatement(
            profileID: all.profileID, sql: all.sql, startedAt: all.startedAt, duration: all.duration + round.duration,
            status: all.status, rowCount: rows, errorMessage: nil
        )
    }
}

private extension ExecutedStatement {
    func with(sql: String) -> ExecutedStatement {
        ExecutedStatement(
            profileID: profileID, sql: sql, startedAt: startedAt, duration: duration, status: status, rowCount: rowCount,
            errorMessage: errorMessage
        )
    }
}
