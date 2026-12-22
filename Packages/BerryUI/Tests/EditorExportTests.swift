import BerryCore
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryUI

/// An editor result holds at most the rows of the automatic limit. Exporting
/// all of them means running the statement a second time, which is only
/// allowed for a statement proven to read and nothing else.
@MainActor
@Suite("Export from an editor result")
struct EditorExportTests {
    private static let rows = RecordedConnection.Reply.rows(
        "people", columns: ["id"], rows: [[.int(1)], [.int(2)], [.int(3)]]
    )

    /// Runs `sql` in an editor tab and returns the document with its result.
    private func run(_ sql: String, on fixture: RowExportFixture, autoLimit: Int? = 1000) async throws -> EditorDocument {
        let document = EditorDocument(title: "Query", text: sql)
        document.autoLimit = autoLimit
        await withCheckedContinuation { continuation in
            document.run(.all, on: fixture.session, presenter: nil) { continuation.resume() }
        }
        try #require(document.results.count == 1)
        return document
    }

    @Test func readStatementRequeries() async throws {
        let fixture = RowExportFixture(replies: [Self.rows])
        defer { fixture.removeFile() }
        let document = try await run("SELECT * FROM people", on: fixture, autoLimit: 3)

        let source = document.results[0].exportSource(session: fixture.session)

        #expect(await fixture.export(source) == .finished(rowCount: 3))
        #expect(fixture.connection.statements == ["SELECT * FROM people LIMIT 3", "SELECT * FROM people"])
        #expect(try fixture.fileText() == "id\n1\n2\n3\n")
    }

    @Test(arguments: [
        "INSERT INTO people (id) VALUES (3) RETURNING id",
        "WITH gone AS (DELETE FROM people RETURNING id) SELECT id FROM gone",
        "SELECT nextval('people_id_seq')",
        "SELECT * FROM people FOR UPDATE",
        "CALL people_report()",
    ])
    func nonReadStatementExportsLoadedRowsOnly(sql: String) async throws {
        let fixture = RowExportFixture(replies: [Self.rows])
        defer { fixture.removeFile() }
        let document = try await run(sql, on: fixture, autoLimit: nil)

        let source = document.results[0].exportSource(session: fixture.session)

        #expect(source.query == nil)
        #expect(!source.offersEveryRowFirst)
        #expect(source.loadedRowsOnlyReason != nil)
        #expect(await fixture.export(source, everyRow: true) == .finished(rowCount: 3))
        #expect(fixture.connection.statements == [sql])
    }

    /// MySQL reads `\'` as a quote inside the string; other engines end the
    /// string there. Text that engines read differently is not proven.
    @Test func dialectOnlyReadExportsLoadedRowsOnly() async throws {
        let sql = #"SELECT * FROM people WHERE name = 'O\'Brien'"#
        let fixture = RowExportFixture(driver: .mysql, replies: [Self.rows])
        defer { fixture.removeFile() }
        let document = try await run(sql, on: fixture, autoLimit: nil)

        let source = document.results[0].exportSource(session: fixture.session)

        #expect(source.query == nil)
        #expect(await fixture.export(source, everyRow: true) == .finished(rowCount: 3))
        #expect(fixture.connection.statements == [sql])
    }

    /// The classifier behind write prompts reads this statement as a read on
    /// MySQL, where a backslash before `%` changes nothing. It is still not
    /// proven: a backslash in a string is read differently from one engine
    /// and one `sql_mode` to the next. A table tab's filter passes on the
    /// classifier alone; an editor statement must not.
    @Test func readOnlyTheClassifierAcceptsExportsLoadedRowsOnly() async throws {
        let sql = #"SELECT * FROM people WHERE name LIKE '50\%'"#
        let classified = DangerGuard.classify(sql, driver: .mysql)
        #expect(!classified.isEmpty)
        #expect(classified.allSatisfy { $0.effect == .read })
        let fixture = RowExportFixture(driver: .mysql, replies: [Self.rows])
        defer { fixture.removeFile() }
        let document = try await run(sql, on: fixture, autoLimit: nil)

        let source = document.results[0].exportSource(session: fixture.session)

        #expect(source.query == nil)
        #expect(source.loadedRowsOnlyReason != nil)
        #expect(await fixture.export(source, everyRow: true) == .finished(rowCount: 3))
        #expect(fixture.connection.statements == [sql])
    }

    /// Fewer rows than the limit means the grid already has all of them, so
    /// running the statement again is offered but not picked.
    @Test func resultBelowTheLimitOffersTheLoadedRowsFirst() async throws {
        let fixture = RowExportFixture(replies: [Self.rows])
        let document = try await run("SELECT * FROM people", on: fixture, autoLimit: 4)

        let source = document.results[0].exportSource(session: fixture.session)

        #expect(source.query != nil)
        #expect(!source.offersEveryRowFirst)
    }

    /// The statement belongs to the session it ran on: another connection
    /// can be attached to a tab that still shows its results.
    @Test func resultOfAnotherSessionExportsLoadedRowsOnly() async throws {
        let fixture = RowExportFixture(replies: [Self.rows])
        let other = RowExportFixture(replies: [Self.rows])
        defer { other.removeFile() }
        let document = try await run("SELECT * FROM people", on: fixture)

        for session in [other.session, nil] {
            let source = document.results[0].exportSource(session: session)
            #expect(source.query == nil)
            #expect(await other.export(source, everyRow: true) == .finished(rowCount: 3))
        }
        #expect(other.connection.statements.isEmpty)
    }

    /// A reopened artifact shows the rows saved with it; its statement never
    /// ran in this session.
    @Test func savedSnapshotExportsLoadedRowsOnly() async throws {
        let fixture = RowExportFixture(replies: [Self.rows])
        let document = EditorDocument(title: "Artifact")
        document.loadSnapshotResults([(sql: "SELECT * FROM people", columns: ["id"], rows: [["1"]])])
        await document.results[0].buffer.waitUntilFinished()

        #expect(document.results[0].exportSource(session: fixture.session).query == nil)
    }

    @Test func dynamoDBProductionExportAsksBeforeRunningAgain() async throws {
        let fixture = RowExportFixture(driver: .dynamodb, isProduction: true, replies: [Self.rows])
        defer { fixture.removeFile() }
        let document = try await run("SELECT * FROM \"people\"", on: fixture, autoLimit: 3)
        let source = document.results[0].exportSource(session: fixture.session)

        #expect(await fixture.export(source, confirming: { _ in false }) == .cancelled)
        #expect(fixture.connection.statements.count == 1)

        #expect(await fixture.export(source, confirming: { _ in true }) == .finished(rowCount: 3))
        #expect(fixture.connection.statements.count == 2)
    }
}
