import Foundation
import Testing

@testable import BerryCore

@Suite("The history of a repeated statement")
struct RepeatedRoundsTests {
    private final class Sink: QueryHistorySink, @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [ExecutedStatement] = []
        private var ends: [Bool] = []
        private var unknownEnds = 0
        var statements: [ExecutedStatement] { lock.withLock { kept } }
        var ended: [Bool] { lock.withLock { ends } }
        var endedUnknown: Int { lock.withLock { unknownEnds } }

        func record(_ statement: ExecutedStatement) { lock.withLock { kept.append(statement) } }
        func transactionEnded(sessionID _: UUID, isSaved: Bool) { lock.withLock { ends.append(isSaved) } }
        func transactionEndedUnknown(sessionID _: UUID) { lock.withLock { unknownEnds += 1 } }
    }

    private let session = UUID()

    private func round(
        _ status: ExecutedStatement.Status, at second: Double = 0, rows: Int? = nil, error: String? = nil,
        in database: String? = nil, transaction: ExecutedStatement.Transaction? = nil
    ) -> ExecutedStatement {
        ExecutedStatement(
            profileID: nil, sql: "EXEC p", startedAt: Date(timeIntervalSince1970: second), duration: .milliseconds(20),
            status: status, rowCount: rows, errorMessage: error, database: database, sessionID: session, transaction: transaction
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

    @Test func theEntryHasTheSessionAndTheDatabaseOfAllRounds() throws {
        for (last, expected) in [("shop", "shop"), ("other", nil)] as [(String, String?)] {
            let sink = Sink()
            let rounds = RepeatedRounds(2, into: sink)
            rounds.record(round(.success, in: "shop"))
            rounds.record(round(.success, in: last))
            let entry = try #require(sink.statements.first)
            #expect(entry.database == expected)
            #expect(entry.sessionID == session)
        }
    }

    /// The history hears of the end of a transaction before it has the entry
    /// of a statement in it.
    @Test(arguments: [
        ([true, true, true], ExecutedStatement.Transaction.saved), ([false, false, false], .undone),
        ([true, false, false], .saved), ([false, false, true], .saved),
    ])
    func aCommitInTheBatchReachesTheOtherStatements(isSaved: [Bool], expected: ExecutedStatement.Transaction) {
        let sink = Sink()
        let run = RepeatedRun(into: sink)
        // One round more is expected than runs, so that all of them are held.
        let change = run.rounds(4), end = run.rounds(4)
        for isRoundSaved in isSaved {
            change.record(round(.success, transaction: .open))
            end.transactionEnded(sessionID: session, isSaved: isRoundSaved)
            end.record(round(.success, transaction: isRoundSaved ? .saved : .undone))
        }
        #expect(sink.statements.isEmpty)
        run.finish()
        #expect(sink.statements.map(\.sql) == ["EXEC p\nGO 3", "EXEC p\nGO 3"])
        #expect(sink.statements.first?.transaction == expected)
        // The entry comes after the end and has to say when that was.
        #expect(sink.statements.first?.settledAt != nil)
        #expect(sink.ended == isSaved)
    }

    @Test func aCommitWithoutAnAnswerLeavesTheOtherStatementsUnsettled() throws {
        let sink = Sink()
        let run = RepeatedRun(into: sink)
        let change = run.rounds(2), end = run.rounds(2)
        change.record(round(.success, transaction: .open))
        end.transactionEndedUnknown(sessionID: session)
        run.finish()
        let entry = try #require(sink.statements.first)
        #expect(entry.transaction == nil)
        #expect(entry.settledAt != nil)
        #expect(sink.endedUnknown == 1)
        #expect(sink.ended.isEmpty)
    }

    @Test func theCountIsNoPartOfTheStatement() {
        #expect(RepeatedRounds.statement(of: "EXEC p\nGO 3") == "EXEC p")
        #expect(RepeatedRounds.statement(of: "SELECT 1 AS\nGO") == "SELECT 1 AS\nGO")
    }
}
