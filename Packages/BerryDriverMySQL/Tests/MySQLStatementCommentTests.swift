import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMySQL

private func config(_ name: String?, host: String, port: Int) -> ConnectionConfig {
    let config = ConnectionConfig(
        driver: .mysql, name: "Ana's orders", host: host, port: port,
        username: "berry", password: "secret", database: "berry", tlsMode: .disable
    )
    return name.map(config.withApplicationName) ?? config
}

/// The process lists of MySQL and MariaDB have no column for a client's
/// name, so a connection beside the user's says in each statement what it is
/// for.
@Suite("MySQL purpose comment")
struct MySQLStatementCommentTests {
    private func sent(
        by name: String?, version: String = "8.4.13", limit: Duration? = nil,
        _ use: (MySQLDriverConnection) async throws -> Void
    ) async throws -> [String] {
        let stub = try await MySQLStatementStubServer(version: version)
        let connection = try await MySQLDriverConnection(config: config(name, host: "127.0.0.1", port: stub.port))
        if let limit { #expect(await connection.boundEachStatement(by: limit)) }
        try await use(connection)
        await connection.close()
        let prepared = try await stub.observed().prepared
        try await stub.stop()
        return prepared
    }

    /// The stub answers it at once.
    private static let read = "SELECT 'short'"

    private func run(_ sql: String, on connection: MySQLDriverConnection) async throws {
        for try await _ in connection.execute(sql) {}
    }

    @Test(arguments: [nil, "BerryDB"])
    func theUsersConnectionSendsWhatWasTyped(name: String?) async throws {
        #expect(try await sent(by: name) { try await run(Self.read, on: $0) } == [Self.read])
    }

    @Test func aSideConnectionSaysWhatItIsFor() async throws {
        let sent = try await sent(by: "BerryDB metadata") { try await run(Self.read, on: $0) }

        #expect(sent == ["/* BerryDB metadata */ " + Self.read])
    }

    @Test(arguments: [
        ("8.4.13", "SELECT /*+ MAX_EXECUTION_TIME(15000) */ 'short'"),
        ("11.8.9-MariaDB", "SET STATEMENT max_statement_time=15 FOR SELECT 'short'"),
    ])
    func theTimeLimitStandsBehindTheComment(version: String, limited: String) async throws {
        let sent = try await sent(by: "BerryDB AI (read-only)", version: version) {
            for try await _ in $0.executeReadOnly(Self.read, timeout: .seconds(15)) {}
        }

        #expect(sent == ["/* BerryDB AI (read-only) */ " + limited])
    }

    /// A name can neither end the comment nor turn it into a hint or an
    /// executable comment.
    @Test func aNameStaysInsideTheComment() {
        func comment(_ name: String?) -> String { MySQLDriverConnection.comment(for: config(name, host: "h", port: 1)) }

        #expect(comment("BerryDB */ DROP TABLE t; /*") == "/* BerryDB  DROP TABLE t  */ ")
        #expect(comment("!50000 x\n") == "/* 50000 x */ ")
        #expect(comment(nil).isEmpty)
        #expect(comment("BerryDB").isEmpty)
        #expect(!comment("BerryDB plan").contains("Ana"))
    }
}

@Suite("MySQL purpose comment on a server", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLStatementCommentServerTests {
    private func open(_ server: TestServer, as name: String) async throws -> MySQLDriverConnection {
        try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "comment", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ).withApplicationName(name))
    }

    /// What the server lists for `connection` once it runs a SLEEP.
    private func listed(_ connection: MySQLDriverConnection, by reader: MySQLDriverConnection) async throws -> String {
        let id = try #require(connection.serverSessionID)
        let query = "SELECT INFO FROM information_schema.PROCESSLIST WHERE ID = \(id.text)"
        let deadline = ContinuousClock.now + hangLimit
        while ContinuousClock.now < deadline {
            if case .text(let info)? = try await reader.queryAll(query).first?.first, info.contains("SLEEP") { return info }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        Issue.record("the process list never showed the statement")
        return ""
    }

    /// The three ways a statement leaves a side connection, with and
    /// without a time limit.
    @Test(arguments: TestServer.mysqlFamily)
    func theProcessListShowsThePurpose(server: TestServer) async throws {
        let reader = try await open(server, as: "BerryDB")
        for limit in [nil, Duration.seconds(600)] {
            for way in ["execute", "read-only", "catalog"] {
                let side = try await open(server, as: "BerryDB metadata")
                if let limit { #expect(await side.boundEachStatement(by: limit)) }
                let running = Task {
                    switch way {
                    case "execute": for try await _ in side.execute("SELECT SLEEP(600)") {}
                    case "read-only": for try await _ in side.executeReadOnly("SELECT SLEEP(600)", timeout: .seconds(600)) {}
                    default: _ = try await side.queryAll("SELECT SLEEP(600)")
                    }
                }
                let info = try await listed(side, by: reader)
                #expect(info.hasPrefix("/* BerryDB metadata */ "), "\(way): \(info)")
                let id = try #require(side.serverSessionID)
                // The list shows the text while the statement is only
                // prepared, and a KILL QUERY then does not end what runs next.
                let ending = Task {
                    while !Task.isCancelled {
                        _ = try? await reader.queryAll("KILL QUERY \(id.text)")
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                }
                _ = await running.result
                ending.cancel()
                await ending.value
                await side.close()
            }
        }
        let user = try await open(server, as: "BerryDB")
        let running = Task { for try await _ in user.execute("SELECT SLEEP(600)") {} }
        #expect(try await listed(user, by: reader) == "SELECT SLEEP(600)")
        running.cancel()
        _ = await running.result
        await user.close()
        await reader.close()
    }

    /// The statement would sleep for longer than a test may take, so it ends
    /// only by its limit.
    @Test(arguments: TestServer.mysqlFamily)
    func aTimeLimitEndsACommentedStatement(server: TestServer) async throws {
        let side = try await open(server, as: "BerryDB metadata")
        #expect(await side.boundEachStatement(by: .milliseconds(200)))
        try await within {
            _ = try? await side.queryAll("SELECT SLEEP(3600)")
            do { for try await _ in side.execute("SELECT SLEEP(3600)") {} } catch {}
            do { for try await _ in side.executeReadOnly("SELECT SLEEP(3600)", timeout: .milliseconds(200)) {} } catch {}
        }
        await side.close()
    }
}
