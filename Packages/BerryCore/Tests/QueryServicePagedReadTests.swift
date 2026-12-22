import BerryDriverDynamoDB
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// A dialect without a LIMIT clause leaves nothing in the statement that
/// bounds a SELECT, so the row limit goes to the connection instead.
@Suite("QueryService paged reads")
struct QueryServicePagedReadTests {
    static let rows: [[BerryValue]] = (0..<2500).map { [.int(Int64($0))] }

    private func connection() -> PagedConnection {
        PagedConnection(columns: ["n"], rows: Self.rows)
    }

    private func session(on connection: any DriverConnection, dialect: any SQLDialect = PartiQLDialect()) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: .dynamodb, name: "paged"),
            connection: connection,
            capabilities: Capabilities(), dialect: dialect,
            driverDisplayName: "Paged", tunnel: nil, recordHistory: false
        )
    }

    private func drain(
        _ stream: AsyncThrowingStream<ResultEvent, Error>
    ) async throws -> (rows: [[BerryValue]], stats: QueryStats?) {
        var rows: [[BerryValue]] = []
        var stats: QueryStats?
        for try await event in stream {
            switch event {
            case .columns: break
            case .rows(let batch): rows += batch
            case .complete(let complete): stats = complete
            }
        }
        return (rows, stats)
    }

    @Test func dialectWithoutLimitClauseUsesPagedRead() async throws {
        let connection = connection()
        let result = try await drain(QueryService.execute(
            #"SELECT * FROM "T" WHERE "limit" = 5"#, on: session(on: connection), autoLimit: 1000
        ))
        #expect(result.rows == Array(Self.rows.prefix(1000)))
        #expect(result.stats?.resume != nil)
        guard case .page(let sql, rowBudget: 1000, offset: 0) = try #require(connection.calls.first) else {
            Issue.record("the statement was not read page by page: \(connection.calls)")
            return
        }
        #expect(sql.trimmingCharacters(in: .whitespaces) == #"SELECT * FROM "T" WHERE "limit" = 5"#)
        #expect(connection.calls.count == 1)
    }

    @Test func selectAllWithoutLimitClauseUsesPagedRead() async throws {
        let connection = connection()
        let result = try await drain(QueryService.selectAll(table: TableRef(name: "T"), on: session(on: connection)))
        #expect(result.rows == Array(Self.rows.prefix(1000)))
        #expect(result.stats?.resume != nil)
        // The text `PartiQLNativeTranslation.scanTable` recognizes.
        #expect(connection.calls == [.page(#"SELECT * FROM "T" "#, rowBudget: 1000, offset: 0)])
    }

    /// An export and "No limit" pass no row limit and must get every row.
    @Test func withoutARowLimitTheWholeResultIsRead() async throws {
        let connection = connection()
        let result = try await drain(QueryService.execute(
            #"SELECT * FROM "T""#, on: session(on: connection), autoLimit: nil
        ))
        #expect(result.rows.count == Self.rows.count)
        #expect(connection.calls == [.execute(#"SELECT * FROM "T""#)])
    }

    @Test func dialectWithALimitClauseKeepsTheLimitInTheStatement() async throws {
        let connection = connection()
        let session = session(on: connection, dialect: TestSQLDialect())
        _ = try await drain(QueryService.execute("SELECT * FROM t", on: session, autoLimit: 10))
        _ = try await drain(QueryService.selectAll(table: TableRef(name: "t"), on: session, limit: 10))
        #expect(connection.calls == [
            .execute("SELECT * FROM t LIMIT 10"), .execute(#"SELECT * FROM "t" LIMIT 10"#),
        ])
    }

    @Test func connectionWithoutPagedReadsRunsTheStatement() async throws {
        let connection = RecordedConnection(replies: [.rows(#"SELECT * FROM "T""#, columns: ["n"], rows: [[.int(1)]])])
        let result = try await drain(QueryService.execute(#"SELECT * FROM "T""#, on: session(on: connection)))
        #expect(result.rows == [[.int(1)]])
        #expect(connection.calls.map(\.entryPoint) == [.execute])
    }

    @Test func statementSentElsewhereIsNotPagedOnTheSessionConnection() async throws {
        let connection = connection()
        let elsewhere = RecordedConnection(matching: .contains)
        _ = try await drain(QueryService.execute(
            #"SELECT * FROM "T""#, on: session(on: connection), via: { elsewhere.execute($0) }
        ))
        #expect(connection.calls.isEmpty)
        #expect(elsewhere.statements.count == 1)
    }

    @Test func loadMoreContinuesTheStatementTheCursorCameFrom() async throws {
        let connection = connection()
        let session = session(on: connection)
        let first = try await drain(QueryService.selectAll(table: TableRef(name: "T"), on: session))
        let second = try await drain(QueryService.loadMore(try #require(first.stats?.resume), on: session))
        #expect(second.rows == Array(Self.rows[1000..<2000]))
        let third = try await drain(QueryService.loadMore(try #require(second.stats?.resume), on: session))
        #expect(third.rows == Array(Self.rows[2000...]))
        #expect(third.stats?.resume == nil)
        #expect(connection.calls == [0, 1000, 2000].map {
            .page(#"SELECT * FROM "T" "#, rowBudget: 1000, offset: $0)
        })
    }

    /// The tab that holds the cursor can outlive the connection that made it.
    @Test func loadMoreOnAConnectionWithoutPagedReadsFails() async throws {
        let session = session(on: RecordedConnection())
        await #expect(throws: DriverError.self) {
            _ = try await drain(QueryService.loadMore(PageCursor(sql: "SELECT 1", position: 1), on: session))
        }
    }
}
