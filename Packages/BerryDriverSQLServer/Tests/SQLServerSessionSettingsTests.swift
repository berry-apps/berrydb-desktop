import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// The settings a connection has from its start decide whether the server
/// refuses a value or loses it, and what NULL and a double quote mean.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("SQL Server session settings", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerSessionSettingsTests {
    private func config(_ server: TestServer) -> ConnectionConfig {
        ConnectionConfig(
            driver: .sqlserver, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: "tempdb"
        )
    }

    /// `#t (n, s)` is empty.
    private func with(_ server: TestServer, _ body: (SQLServerConnection) async throws -> Void) async throws {
        let connection = try await SQLServerConnection(config: config(server))
        do {
            _ = try await SQLServerRepro.run(connection, "CREATE TABLE #t (n int, s varchar(5))")
            try await body(connection)
        } catch {
            await connection.close()
            throw error
        }
        await connection.close()
    }

    /// The bits of `@@OPTIONS`
    /// (https://learn.microsoft.com/en-us/sql/database-engine/configure-windows/configure-the-user-options-server-configuration-option).
    private enum Option {
        static let implicitTransactions: Int64 = 2, cursorCloseOnCommit: Int64 = 4
        static let ansiWarnings: Int64 = 8
        static let others: Int64 = 16 | 32 | 64 | 256 | 1024 | 4096
    }

    private func options(_ connection: SQLServerConnection) async throws -> Int64 {
        guard case .int(let options)? = try await connection.queryAll("SELECT @@OPTIONS").first?.first else { return 0 }
        return options
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aConnectionHasTheSettingsOfOtherClients(server: TestServer) async throws {
        try await with(server) { connection in
            let set = Option.ansiWarnings | Option.others
            let all = set | Option.implicitTransactions | Option.cursorCloseOnCommit
            let options = try await self.options(connection)
            #expect(options & all == set)
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aServerThatRefusesThemIsNotUsed(server: TestServer) async throws {
        do {
            let connection = try await SQLServerConnection(config: config(server), sessionSettings: ["ANSI_NULLS", "NO_SUCH_SETTING"])
            await connection.close()
            Issue.record("connected without the settings")
        } catch DriverError.connectionFailed(let reason) {
            #expect(reason.contains("ANSI_NULLS, NO_SUCH_SETTING"), "\(reason)")
        }
    }

    /// The app sends statements of its own in between.
    @Test(arguments: TestServer.sqlServerFamily)
    func aSettingOfTheUserStays(server: TestServer) async throws {
        try await with(server) { connection in
            _ = try await SQLServerRepro.run(connection, "SET ANSI_WARNINGS OFF")
            _ = try await SQLServerRepro.run(connection, "SET TEXTSIZE 10")
            try await connection.setDatabase("master")
            _ = await connection.serverTransactionState()
            let options = try await self.options(connection)
            #expect(options & (Option.ansiWarnings | Option.others) == Option.others)
        }
    }

    @Test(arguments: TestServer.sqlServerFamily, ["(99999999999, 'a')", "(1, 'too long')", "(1/0, 'a')"])
    func aValueThatDoesNotFitIsRefused(server: TestServer, row: String) async throws {
        try await with(server) { connection in
            await #expect(throws: DriverError.self) {
                try await SQLServerRepro.run(connection, "INSERT INTO #t VALUES (2, 'b'), \(row)")
            }
            let stored = try await connection.queryAll("SELECT n FROM #t")
            #expect(stored.isEmpty)
        }
    }

    /// The aggregate's warning about NULL is no error, also between rows.
    @Test(arguments: TestServer.sqlServerFamily)
    func nullAndQuotesMeanWhatTheyDoElsewhere(server: TestServer) async throws {
        try await with(server) { connection in
            _ = try await SQLServerRepro.run(connection, "INSERT INTO #t VALUES (1, 'a'), (NULL, NULL)")
            let rows = try await SQLServerRepro.run(connection, """
                SELECT SUM(n) FROM #t GROUP BY s ORDER BY s; SELECT COUNT(*) FROM #t WHERE s = NULL;
                SELECT s + 'b' FROM #t ORDER BY s; SELECT "n" FROM #t WHERE s = 'a'; SELECT MAX(n) FROM #t
                """).rows
            #expect(rows == [[.null], [.int(1)], [.int(0)], [.null], [.text("ab")], [.int(1)], [.int(1)]])
        }
    }

    /// The server refuses every write to them from a session without the
    /// settings
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-statements-transact-sql).
    @Test(arguments: TestServer.sqlServerFamily)
    func aTableWithAFilteredIndexOrAnIndexedViewCanBeChanged(server: TestServer) async throws {
        try await with(server) { connection in
            let name = "berry_settings_\(UUID().uuidString.prefix(8).lowercased())"
            func run(_ batches: [String]) async throws {
                for batch in batches { _ = try await SQLServerRepro.run(connection, batch) }
            }
            var failure: (any Error)?
            do {
                try await run([
                    "CREATE TABLE dbo.\(name) (id int NOT NULL PRIMARY KEY, n int NOT NULL, doubled AS n * 2)",
                    "CREATE INDEX few ON dbo.\(name) (n) WHERE n > 5", "CREATE INDEX twice ON dbo.\(name) (doubled)",
                    "CREATE VIEW dbo.\(name)_v WITH SCHEMABINDING AS SELECT id, n FROM dbo.\(name) WHERE n > 1",
                    "CREATE UNIQUE CLUSTERED INDEX seen ON dbo.\(name)_v (id)",
                    "INSERT INTO dbo.\(name) VALUES (1, 1), (2, 2), (3, 7)", "UPDATE dbo.\(name) SET n = 8 WHERE id = 1",
                    "DELETE FROM dbo.\(name) WHERE id = 2",
                ])
                let seen = try await connection.queryAll("SELECT id FROM dbo.\(name)_v ORDER BY id")
                #expect(seen == [[.int(1)], [.int(3)]])
            } catch {
                failure = error
            }
            try? await run(["DROP VIEW dbo.\(name)_v"])
            try? await run(["DROP TABLE dbo.\(name)"])
            if let failure { throw failure }
        }
    }
}
