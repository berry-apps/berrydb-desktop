import BerryDriverKit
import BerryDriverTestKit
import Foundation
import NIOCore
import NIOPosix
import Testing

@testable import BerryDriverMySQL

/// `MySQLLargeResultTests` on every server of `TestServer.mysqlFamily`, with
/// and without TLS, whose handler asks for reads of its own; skipped when
/// none is set.
@Suite("MySQL large result on servers", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLLargeResultLiveTests {
    /// Ten million rows, which the server makes up while it sends them.
    private static let manyRows: String = {
        let digits = "(" + (0...9).map { "SELECT \($0) AS n" }.joined(separator: " UNION ALL ") + ")"
        let tables = ["a", "b", "c", "d", "e", "f", "g"].map { "\(digits) \($0)" }
        return "SELECT a.n, REPEAT('x', 50) FROM " + tables.joined(separator: " CROSS JOIN ")
    }()

    /// Runs `body` with a connection on `loop` and closes it however `body`
    /// goes: MySQLNIO stops a debug build when a connection goes away open.
    private func withConnection(
        to server: TestServer, _ tlsMode: TLSMode, on loop: any EventLoop,
        _ body: (MySQLDriverConnection) async throws -> Void
    ) async throws {
        let connection = try await within {
            try await MySQLDriverConnection(
                config: ConnectionConfig(
                    driver: .mysql, name: "large-result-live", host: server.host, port: server.port,
                    username: server.username, password: server.password, database: server.database, tlsMode: tlsMode
                ),
                on: loop
            )
        }
        do {
            try await body(connection)
        } catch {
            await connection.close()
            throw error
        }
        await connection.close()
    }

    /// Reads until the first batch, waits for the connection to stop reading
    /// and drops the stream once `body` has run.
    private func whileStalled(_ connection: MySQLDriverConnection, _ body: () async throws -> Void) async throws {
        for try await event in connection.execute(Self.manyRows) {
            guard case .rows = event else { continue }
            try await within {
                while await !connection.isReadGateShutForTesting { try await Task.sleep(nanoseconds: 2_000_000) }
            }
            try await body()
            #expect(await connection.isReadGateShutForTesting)
            return
        }
    }

    @Test(arguments: TestServer.mysqlFamily, [TLSMode.prefer, .disable])
    func aStalledReaderHoldsUpNobodyElse(server: TestServer, tlsMode: TLSMode) async throws {
        // One loop of the shared group for both, which outlives a failure.
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        try await withConnection(to: server, tlsMode, on: loop) { connection in
            try await whileStalled(connection) {
                try await withConnection(to: server, tlsMode, on: loop) { other in
                    let answer = try await within { try await other.queryAll("SELECT 1") }
                    #expect(answer == [[.int(1)]])
                }
            }

            // The dropped stream cancelled its statement.
            var rows = 0
            for try await event in connection.execute(Self.manyRows + " LIMIT 50000") {
                if case .rows(let batch) = event { rows += batch.count }
            }
            #expect(rows == 50_000)
        }
    }
}
