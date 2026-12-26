import Foundation
import Testing

@testable import BerryCore

@Suite("The history of a repeated statement")
struct RepeatedRoundsTests {
    private final class Sink: QueryHistorySink, @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [ExecutedStatement] = []
        var statements: [ExecutedStatement] { lock.withLock { kept } }

        func record(_ statement: ExecutedStatement) { lock.withLock { kept.append(statement) } }
    }

    private func round(
        _ status: ExecutedStatement.Status, at second: Double = 0, rows: Int? = nil, error: String? = nil
    ) -> ExecutedStatement {
        ExecutedStatement(
            profileID: nil, sql: "EXEC p", startedAt: Date(timeIntervalSince1970: second), duration: .milliseconds(20),
            status: status, rowCount: rows, errorMessage: error
        )
    }

    @Test func allRoundsAreOneEntry() throws {
        let sink = Sink()
        let rounds = RepeatedRounds(3, into: sink)
        for second in 1...3 {
            #expect(sink.statements.isEmpty)
            rounds.record(round(.success, at: Double(second), rows: 2))
        }
        let entry = try #require(sink.statements.first)
        #expect(entry.sql == "EXEC p\nGO 3")
        let read = try #require(RepeatedRounds.rounds(in: entry.sql))
        #expect(read.statement == "EXEC p")
        #expect(read.count == 3)
        for once in ["EXEC p", "EXEC p\nGO", "SELECT 1 AS\nGO, 2", "EXEC p\nGO 1"] {
            #expect(RepeatedRounds.rounds(in: once)?.count == nil, "\(once)")
        }
        #expect(entry.startedAt == Date(timeIntervalSince1970: 1))
        #expect(entry.duration == .milliseconds(60))
        #expect(entry.rowCount == 6)
        rounds.finish()
        #expect(sink.statements.count == 1)
    }

    /// What ran before it is told as well.
    @Test(arguments: [ExecutedStatement.Status.failed, .cancelled, .notCarriedOut, .unconfirmed])
    func aRoundThatDidNotSucceedHasItsOwnEntry(status: ExecutedStatement.Status) {
        let sink = Sink()
        let rounds = RepeatedRounds(500, into: sink)
        for _ in 1...211 { rounds.record(round(.success)) }
        rounds.record(round(status, error: "Duplicate key"))
        rounds.finish()
        #expect(sink.statements.map(\.sql) == ["EXEC p\nGO 211", "EXEC p"])
        #expect(sink.statements.map(\.status) == [.success, status])
        #expect(sink.statements.map(\.errorMessage) == [nil, "Duplicate key"])
        #expect(sink.statements.map(\.rowCount) == [nil, nil])
    }

    /// Stopped between two rounds. The entry of a stopped statement can also
    /// arrive after the run is over.
    @Test func aRunThatEndsEarlyLosesNothing() {
        let sink = Sink()
        let rounds = RepeatedRounds(5, into: sink)
        rounds.record(round(.success))
        rounds.finish()
        #expect(sink.statements.map(\.sql) == ["EXEC p"])
        rounds.record(round(.success))
        #expect(sink.statements.count == 2)
    }
}
