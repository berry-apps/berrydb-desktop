import BerryDriverKit
import BerryDriverLibSQL
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Plans of a real sqld, which runs its own version of SQLite and sends
/// every value over HTTP.
@Suite("Plan summary on libSQL", .serialized, .enabled(if: LibSQLTestServer.libsql != nil), .oneAtATimeOnLibSQL, .timeLimit(.minutes(1)))
@MainActor
struct LibSQLPlanServerTests {
    private func run(_ sql: String, on session: Session) async throws {
        for try await _ in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {}
    }

    @Test func plansSayWhatIsReadInFull() async throws {
        DriverRegistry.register(LibSQLDriver.self)
        let server = try #require(LibSQLTestServer.libsql)
        let manager = ConnectionManager()
        let session = try await manager.open(.libsql(
            host: "http://\(server.host):\(server.port)", port: server.port, authToken: server.authToken, tlsMode: .disable
        ))
        let table = "berry plan \(UUID().uuidString.prefix(8).lowercased())"
        var failure: (any Error)?
        do {
            try await run("CREATE TABLE \"\(table)\" (id INTEGER PRIMARY KEY, city TEXT, name TEXT)", on: session)
            try await run("CREATE INDEX \"ix \(table)\" ON \"\(table)\" (city)", on: session)
            let objects = try await SchemaCatalog(session: session).objects()

            func summary(_ statement: String) async throws -> PlanSummary? {
                let steps = try QueryService.planSteps(for: statement, on: session)
                let raw = try await QueryService.capturePlan(steps, on: session)
                let schema = await PlanReader.schema(for: statement, objects: objects, on: session)
                guard case .plan(_, let summary) = PlanReader.read(
                    raw, statement: statement, objects: objects, schema: schema, driver: .libsql
                ) else { return nil }
                return summary
            }

            let scan = try await summary("SELECT * FROM \"\(table)\" t WHERE name = 'x'")
            #expect(scan?.finding == .readsEveryRow(of: table))
            #expect(scan?.advice == .init(table: table, column: "name"))
            #expect(try await summary("SELECT * FROM \"\(table)\" t WHERE city = 'x'")?.finding
                == .findsRows(.init(names: [table], index: .named("ix \(table)", coversTheRead: false), range: nil)))
            // A plan without steps has no summary.
            #expect(try await summary("DELETE FROM \"\(table)\"") == nil)
        } catch {
            failure = error
        }
        try? await run("DROP TABLE IF EXISTS \"\(table)\"", on: session)
        await manager.close(session.id)
        if let failure { throw failure }
    }
}
