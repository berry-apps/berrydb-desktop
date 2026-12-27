import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// psql and mysql import a script as an account whose password holds the
/// characters the two password file formats treat specially, on every
/// server of `TestServer.postgresFamily` and `TestServer.mysqlFamily`.
///
/// Each run goes the way an import from the app does: the gate approves it,
/// `Session.cliInvocation` writes the password file, the app's launcher
/// starts the client found on this machine, and the files are removed. The
/// script inserts `CURRENT_USER` into a table only that account was granted,
/// so a row proves the client signed in as it. A run with another password
/// is refused by the server, which proves the server checks the password
/// and the client did not get in without one.
@Suite(
    "Client tools sign in with a password read from a file",
    .serialized,
    .enabled(if: !TestServer.postgresFamily.isEmpty || !TestServer.mysqlFamily.isEmpty)
)
struct ClientPasswordFileLiveTests {
    /// A colon, a backslash, a hash sign and both quotes together; a
    /// backslash at the end; a hash sign first, with a space at either end;
    /// text outside ASCII.
    static let passwords = [#"p:w\d#'"x"#, #"end\"#, " #lead and trail ", "mật khẩu ✓ à"]
    /// A PostgreSQL password file holds a carriage return inside the line.
    static let postgresPasswords = passwords + ["car\rriage"]
    /// An option file also holds line breaks, written as escapes.
    static let mysqlPasswords = passwords + ["line\nbreak\r", "cr\r\nlf"]

    private struct ToolRun {
        let output: ExternalToolOutput
        var status: Int32 { output.terminationStatus }
        var errors: String { String(decoding: output.standardError, as: UTF8.self) }
    }

    private struct Approves: WritePrompter {
        func present(_ prompt: WritePrompt) async -> WritePromptAnswer { .approved(typed: nil) }
    }

    /// The profile's exported roots are not needed: the runs verify no
    /// certificate.
    private struct UnexpectedTrustRootExport: Error {}

    /// Imports `script` with `executable` as `user`, through the gate and
    /// the app's own launcher, and checks that the run's password file is
    /// gone afterwards. `unchecked` is a script the program gets instead,
    /// which the app has not read.
    private static func run(
        _ executable: CLIExecutable, at tool: URL, script: String, unchecked: String? = nil,
        as user: String, password: String, on admin: Session, tlsMode: TLSMode
    ) async throws -> ToolRun {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClientPasswordFileLiveTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let directory = scratch.appendingPathComponent("auth", isDirectory: true)
        let file = scratch.appendingPathComponent("import.sql")
        try script.write(to: file, atomically: true, encoding: .utf8)

        let config = ConnectionConfig(
            driver: admin.config.driver, name: "import", host: admin.config.host, port: admin.config.port,
            username: user, password: password, database: admin.config.database, tlsMode: tlsMode
        )
        // The session only carries the profile to the tool; nothing is sent
        // on its connection, which stays the administrator's.
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: config, connection: admin.connection,
            capabilities: admin.capabilities, dialect: admin.dialect,
            driverDisplayName: admin.driverDisplayName, tunnel: nil, recordHistory: false
        )
        let approved = try await ExternalToolGate.approve(
            ExternalToolPlan(executable: executable, executableURL: tool, fileURL: file), on: session, presenter: Approves()
        )
        defer { approved.finish() }
        let invocation = try session.cliInvocation(
            for: executable, fileURL: file, mysqlClient: try await approved.mysqlClient(),
            inheritedEnvironment: ProcessInfo.processInfo.environment,
            systemTrustRoots: { throw UnexpectedTrustRootExport() },
            passwordDirectory: directory
        )
        let passwordFile = try #require(invocation.temporaryFiles.first)
        #expect(passwordFile.deletingLastPathComponent().path == directory.path)
        #expect(invocation.environment["PGPASSWORD"] == nil && invocation.environment["MYSQL_PWD"] == nil)
        let output: ExternalToolOutput
        do {
            if let unchecked {
                let other = scratch.appendingPathComponent("unchecked.sql")
                try unchecked.write(to: other, atomically: true, encoding: .utf8)
                output = try await ProcessToolLauncher().run(ExternalToolCommand(
                    executableURL: tool, arguments: invocation.arguments, environment: invocation.environment,
                    standardInput: other, capturesStandardOutput: false
                ))
            } else {
                output = try await approved.launch(invocation)
            }
        } catch {
            invocation.removeTemporaryFiles()
            throw error
        }
        invocation.removeTemporaryFiles()
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        return ToolRun(output: output)
    }

    private static func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    /// The numbers the imports inserted, in order.
    private static func inserted(into table: String, by user: String, on session: Session) async throws -> [String] {
        try await rows("SELECT n, who FROM \(table) ORDER BY n", on: session).map { row in
            let who = row.last?.displayString ?? "nobody"
            #expect(who.hasPrefix(user), "inserted by \(who)")
            return row.first?.displayString ?? ""
        }
    }

    // MARK: - PostgreSQL

    @Test(arguments: TestServer.postgresFamily)
    func psqlSignsInWithThePasswordFile(server: TestServer) async throws {
        let psql = try #require(
            SQLCLIImporter.findExecutable(.psql),
            "no psql on this machine: install the PostgreSQL client tools, e.g. Homebrew's libpq"
        )
        DriverRegistry.register(PostgresDriver.self)
        let manager = ConnectionManager()
        let admin = try await manager.open(ConnectionConfig(
            driver: .postgres, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let name = "berry_pwfile_\(String(UUID().uuidString.prefix(8)).lowercased())"
        // Cleaned up before returning: a deferred Task would not run before
        // the test process exits.
        var failure: (any Error)?
        do {
            try await Self.importAsPostgresRole(name, psql: psql, server: server, admin: admin)
        } catch {
            failure = error
        }
        _ = try? await Self.rows("DROP TABLE IF EXISTS \(name)", on: admin)
        _ = try? await Self.rows("DROP ROLE IF EXISTS \(name)", on: admin)
        await manager.close(admin.id)
        if let failure { throw failure }
    }

    private static func importAsPostgresRole(_ name: String, psql: URL, server: TestServer, admin: Session) async throws {
        let dialect = await UserDesign.dialect(for: admin)
        let database = try #require(server.database)
        _ = try await rows(try #require(dialect.createUserSQL(username: name, password: "first", host: nil)), on: admin)
        _ = try await rows("CREATE TABLE \(name) (n int, who text)", on: admin)
        _ = try await rows("GRANT INSERT ON \(name) TO \(name)", on: admin)

        for (index, password) in postgresPasswords.enumerated() {
            _ = try await rows(try #require(dialect.alterUserPasswordSQL(username: name, password: password, host: nil)), on: admin)
            let run = try await run(
                .psql, at: psql, script: "INSERT INTO \(name) VALUES (\(index), current_user);\n",
                as: name, password: password, on: admin, tlsMode: .disable
            )
            #expect(run.status == 0, "\(server.label) password \(index): \(run.errors)")
        }
        #expect(try await inserted(into: name, by: name, on: admin) == postgresPasswords.indices.map(String.init))

        // A script that changes database, as a `pg_dump --create` dump
        // does, signs in again with the same file.
        let last = try #require(postgresPasswords.last)
        let reconnecting = try await run(
            .psql, at: psql,
            script: "\\connect postgres\n\\connect \(database)\nINSERT INTO \(name) VALUES (100, current_user);\n",
            as: name, password: last, on: admin, tlsMode: .disable
        )
        #expect(reconnecting.status == 0, "\(server.label) \\connect: \(reconnecting.errors)")
        #expect(try await inserted(into: name, by: name, on: admin).last == "100")

        // What pg_dump writes around its text, and rows that look like
        // commands of psql.
        let dump = try await run(
            .psql, at: psql,
            script: "\\restrict abc\nCOPY \(name) (n, who) FROM stdin;\n101\t\(name) \\\\! x\n102\t\(name)\n\\.\n\\unrestrict abc\n",
            as: name, password: last, on: admin, tlsMode: .disable
        )
        #expect(dump.status == 0, "\(server.label) COPY: \(dump.errors)")
        #expect(try await inserted(into: name, by: name, on: admin).suffix(2) == ["101", "102"])

        // psql refuses its own commands as well, at the start of a line and
        // inside one, so a run does not rest on the app finding them.
        for command in ["\\echo 1", "SELECT 1 \\echo 2", "\\unrestrict abc"] {
            let stopped = try await run(
                .psql, at: psql, script: "SELECT 1;\n",
                unchecked: "\(command)\nINSERT INTO \(name) VALUES (150, current_user);\n",
                as: name, password: last, on: admin, tlsMode: .disable
            )
            #expect(stopped.status == 3, "\(server.label) \(command): \(stopped.errors)")
        }
        #expect(try await inserted(into: name, by: name, on: admin).last == "102")

        // The server refuses another password, so the runs above signed in
        // with the one in the file. psql is run with -w and never asks.
        let refused = try await run(
            .psql, at: psql, script: "INSERT INTO \(name) VALUES (200, current_user);\n",
            as: name, password: last + "x", on: admin, tlsMode: .disable
        )
        #expect(refused.status != 0, "\(server.label)")
        #expect(refused.errors.contains("password authentication failed"), "\(server.label): \(refused.errors)")
        #expect(!refused.errors.contains(last), "\(server.label)")
        #expect(try await inserted(into: name, by: name, on: admin).last == "102")
    }

    // MARK: - MySQL and MariaDB

    @Test(arguments: TestServer.mysqlFamily)
    func mysqlSignsInWithTheOptionFile(server: TestServer) async throws {
        let mysql = try #require(
            SQLCLIImporter.findExecutable(.mysql),
            "no mysql client on this machine: install one, e.g. Homebrew's mysql-client"
        )
        DriverRegistry.register(MySQLDriver.self)
        let manager = ConnectionManager()
        let admin = try await manager.open(ConnectionConfig(
            driver: .mysql, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let name = "berry_pwfile_\(String(UUID().uuidString.prefix(8)).lowercased())"
        var failure: (any Error)?
        do {
            try await Self.importAsMySQLUser(name, mysql: mysql, server: server, admin: admin)
        } catch {
            failure = error
        }
        _ = try? await Self.rows("DROP TABLE IF EXISTS `\(name)`", on: admin)
        _ = try? await Self.rows("DROP USER IF EXISTS `\(name)`@`%`", on: admin)
        await manager.close(admin.id)
        if let failure { throw failure }
    }

    private static func importAsMySQLUser(_ name: String, mysql: URL, server: TestServer, admin: Session) async throws {
        let dialect = await UserDesign.dialect(for: admin)
        _ = try await rows(try #require(dialect.createUserSQL(username: name, password: "first", host: "%")), on: admin)
        _ = try await rows("CREATE TABLE `\(name)` (n INT, who VARCHAR(255))", on: admin)
        _ = try await rows("GRANT INSERT ON `\(name)` TO `\(name)`@`%`", on: admin)

        // TLS when the server offers it, as the profile's default mode asks:
        // an account that has not signed in yet is refused a
        // caching_sha2_password login over a plain connection unless the
        // client asks for the server's key
        // (https://dev.mysql.com/doc/refman/8.4/en/caching-sha2-pluggable-authentication.html).
        for (index, password) in mysqlPasswords.enumerated() {
            _ = try await rows(try #require(dialect.alterUserPasswordSQL(username: name, password: password, host: "%")), on: admin)
            let run = try await run(
                .mysql, at: mysql, script: "INSERT INTO `\(name)` VALUES (\(index), CURRENT_USER());\n",
                as: name, password: password, on: admin, tlsMode: .prefer
            )
            #expect(run.status == 0, "\(server.label) password \(index): \(run.errors)")
        }
        #expect(try await inserted(into: "`\(name)`", by: name, on: admin) == mysqlPasswords.indices.map(String.init))

        let last = try #require(mysqlPasswords.last)
        let refused = try await run(
            .mysql, at: mysql, script: "INSERT INTO `\(name)` VALUES (200, CURRENT_USER());\n",
            as: name, password: last + "x", on: admin, tlsMode: .prefer
        )
        #expect(refused.status != 0, "\(server.label)")
        #expect(refused.errors.contains("Access denied"), "\(server.label): \(refused.errors)")
        #expect(!refused.errors.contains(last), "\(server.label)")
        #expect(try await inserted(into: "`\(name)`", by: name, on: admin).count == mysqlPasswords.count)
    }
}
