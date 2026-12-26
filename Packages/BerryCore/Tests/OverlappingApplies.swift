import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Edits applied while other work comes in on the same session, against a
/// server. A row that `observer` has inserted and not yet committed holds the
/// edits up at a known place, and makes them fail once it is committed. The
/// suites of each engine run these with a table `(id INT PRIMARY KEY)`.
@MainActor
struct OverlappingApplies {
    let session: Session
    let observer: Session
    let table: String

    private func run(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    private func insertSQL(_ id: Int) -> String {
        "INSERT INTO \(session.dialect.quoteIdentifier(table)) (id) VALUES (\(id))"
    }

    private func apply(_ ids: Int64...) -> Task<Int, any Error> {
        var changes = ChangeSet(table: TableRef(name: table), pkColumns: ["id"])
        for id in ids { changes.stageInsert(values: ["id": .int(id)]) }
        return Task { [changes, session] in try await changes.apply(on: session).statements }
    }

    private func savedIDs() async throws -> [[BerryValue]] {
        try await run("SELECT id FROM \(session.dialect.quoteIdentifier(table)) ORDER BY id", on: observer)
    }

    private func observe(_ statement: KeyPath<TransactionDialect, String?>) async throws {
        _ = try await run(try #require(session.dialect.transactions[keyPath: statement]), on: observer)
    }

    /// Both run inside the user's transaction. The first fails and is undone,
    /// and what the second reported as applied stays.
    func eachKeepsItsOwnResult() async throws {
        let transaction = TransactionController(session: session)
        #expect(await transaction.begin(session: session))
        #expect(try await apply(1).value == 1)
        try await observe(\.begin)
        _ = try await run(insertSQL(5), on: observer)

        let failing = apply(2, 5)
        try await until { [session] in session.gate.running == .edits }
        let second = apply(3)
        try await session.gate.untilQueued(1)
        try await observe(\.commit)

        await #expect(throws: DriverError.self) { try await failing.value }
        #expect(try await second.value == 1)
        #expect(transaction.isActive)
        #expect(await transaction.commit(session: session), "\(transaction.lastError ?? "")")
        #expect(try await savedIDs() == [[.int(1)], [.int(3)], [.int(5)]])
    }

    /// The edits open a transaction of their own and are undone. A statement
    /// from the editor that came in between stays saved.
    func aStatementStaysOutOfTheirTransaction() async throws {
        try await observe(\.begin)
        _ = try await run(insertSQL(5), on: observer)

        let failing = apply(4, 5)
        try await until { [session] in session.gate.running == .edits }
        let statement = Task { _ = try await run(insertSQL(9), on: session) }
        try await session.gate.untilQueued(1)
        try await observe(\.commit)

        await #expect(throws: DriverError.self) { try await failing.value }
        try await statement.value
        #expect(!SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
        #expect(try await savedIDs() == [[.int(5)], [.int(9)]])
    }
}
