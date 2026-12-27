import BerryDriverKit
import BerryDriverPostgres
import BerryDriverSQLite
import BerryDriverTestKit
import BerryTunnel
import Foundation
import Testing

@testable import BerryCore

@Suite("Session client tool invocation")
struct SessionCLIInvocationTests {
    private let file = URL(fileURLWithPath: "/tmp/dump.sql")

    private func value(after flag: String, in args: [String]) -> String? {
        guard let index = args.firstIndex(of: flag), args.indices.contains(index + 1) else { return nil }
        return args[index + 1]
    }

    private func session(config: ConnectionConfig, connection: any DriverConnection, tunnel: SSHTunnel?) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: config, connection: connection,
            capabilities: Capabilities(), dialect: SQLiteDialect(),
            driverDisplayName: "Test", tunnel: tunnel, recordHistory: false
        )
    }

    private struct UnexpectedExport: Error {}

    /// For profiles that need no exported roots: an export would be a bug.
    private func noRoots() throws -> URL {
        throw UnexpectedExport()
    }

    @Test("A verifying profile without a CA file gets the exported roots in a file removed after the run")
    func exportsSystemRoots() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("berry-roots-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let exported = directory.appendingPathComponent("roots.pem")
        let fixture = "-----BEGIN CERTIFICATE-----\nZml4dHVyZQ==\n-----END CERTIFICATE-----\n"

        let connection = try await SQLiteDriver().connect(.sqlite(path: ":memory:"))
        defer { Task { await connection.close() } }
        let config = ConnectionConfig(
            driver: .postgres, name: "pg", host: "db.example", port: 5432,
            username: "app", database: "appdb", tlsMode: .verifyFull
        )
        let invocation = try session(config: config, connection: connection, tunnel: nil)
            .cliInvocation(
                for: .psql, fileURL: file, mysqlClient: nil, inheritedEnvironment: [:],
                systemTrustRoots: {
                    try fixture.write(to: exported, atomically: true, encoding: .utf8)
                    return exported
                }
            )
        defer { invocation.removeTemporaryFiles() }

        #expect(invocation.environment["PGSSLROOTCERT"] == exported.path)
        #expect(invocation.temporaryFiles == [exported])
        #expect(value(after: "-h", in: invocation.arguments) == "db.example")
        #expect(invocation.environment["PGHOSTADDR"] == nil)

        invocation.removeTemporaryFiles()
        #expect(!FileManager.default.fileExists(atPath: exported.path))
    }

    @Test("psql dials a port of its own through the session's SSH tunnel, not the profile's port")
    func psqlDialsTunnelPort() async throws {
        let knownHostsFile = FileManager.default.temporaryDirectory.appendingPathComponent("berry-kh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: knownHostsFile) }
        let ssh = try await LoopbackSSHServer.start()
        let connection: any DriverConnection
        do {
            connection = try await SQLiteDriver().connect(.sqlite(path: ":memory:"))
        } catch {
            await ssh.close()
            throw error
        }
        let sshConfig = SSHConfig(
            host: "127.0.0.1", port: ssh.port,
            username: LoopbackSSHServer.username, password: LoopbackSSHServer.password,
            acceptsNewHostKeys: true
        )
        let tunnel: SSHTunnel
        do {
            tunnel = try await SSHTunnel.open(
                sshConfig, targetHost: "db.internal.example", targetPort: 5432,
                knownHosts: KnownHostsStore(fileURL: knownHostsFile), needsPort: false
            )
        } catch {
            await ssh.close()
            await connection.close()
            throw error
        }
        let config = ConnectionConfig(
            driver: .postgres, name: "pg", host: "db.internal.example", port: 5432,
            username: "app", database: "appdb", tlsMode: .disable, ssh: sshConfig
        )
        let result = Result {
            try session(config: config, connection: connection, tunnel: tunnel)
                .cliInvocation(for: .psql, fileURL: file, mysqlClient: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots)
        }
        await tunnel.close()
        await ssh.close()
        await connection.close()

        let invocation = try result.get()
        let port = try #require(invocation.tunnelPort?.port)
        #expect(tunnel.localPort == 0)
        #expect(port != 5432 && port != 0)
        #expect(value(after: "-p", in: invocation.arguments) == String(port))
        #expect(value(after: "-h", in: invocation.arguments) == "db.internal.example")
        #expect(invocation.environment["PGHOSTADDR"] == "127.0.0.1")
    }

    @Test("The script options reach the client's arguments")
    func forwardsScriptOptions() async throws {
        let connection = try await SQLiteDriver().connect(.sqlite(path: ":memory:"))
        defer { Task { await connection.close() } }
        let config = ConnectionConfig(
            driver: .postgres, name: "pg", host: "db.example", port: 5432,
            username: "app", database: "appdb", tlsMode: .disable
        )
        let invocation = try session(config: config, connection: connection, tunnel: nil)
            .cliInvocation(
                for: .psql, fileURL: file, mysqlClient: nil, inheritedEnvironment: [:],
                scriptOptions: CLIScriptOptions(stopOnError: false, singleTransaction: true)
            )
        #expect(invocation.arguments.contains("--single-transaction"))
        #expect(invocation.arguments.contains("ON_ERROR_STOP=1"))
        #expect(invocation.arguments.last == "-")
        #expect(invocation.temporaryFiles.isEmpty)
    }

    /// Needs the sshd bastion and postgres16 from Tests/docker/compose.yml.
    /// The profile's host is the docker-network name, reachable only from
    /// the bastion, so psql connecting proves it went through the tunnel.
    @Test(
        "Through a real SSH tunnel psql dials the port opened for it and reaches the server",
        .enabled(if: TestServer.ssh != nil && TestServer.postgres != nil)
    )
    func tunneledPsqlReachesServer() async throws {
        let ssh = try #require(TestServer.ssh)
        let pg = try #require(TestServer.postgres)
        let knownHostsFile = FileManager.default.temporaryDirectory.appendingPathComponent("berry-kh-\(UUID().uuidString)")
        let knownHosts = KnownHostsStore(fileURL: knownHostsFile)
        defer { try? FileManager.default.removeItem(at: knownHostsFile) }
        let tunnel = try await SSHTunnel.open(
            SSHConfig(host: ssh.host, port: ssh.port, username: ssh.username, password: ssh.password, acceptsNewHostKeys: true),
            targetHost: "postgres16", targetPort: 5432, knownHosts: knownHosts
        )
        defer { Task { await tunnel.close() } }
        let config = ConnectionConfig(
            driver: .postgres, name: "pg", host: "postgres16", port: 5432,
            username: pg.username, password: pg.password, database: pg.database,
            tlsMode: .disable,
            ssh: SSHConfig(host: ssh.host, port: ssh.port, username: ssh.username, password: ssh.password, acceptsNewHostKeys: true)
        )
        let connection = try await PostgresDriverConnection(
            config: config.throughTunnel(localPort: tunnel.localPort, socketPath: tunnel.localSocketPath))
        defer { Task { await connection.close() } }

        let script = FileManager.default.temporaryDirectory.appendingPathComponent("berry-select-\(UUID().uuidString).sql")
        try "SELECT 'through-tunnel';\n".write(to: script, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: script) }

        let invocation = try session(config: config, connection: connection, tunnel: tunnel)
            .cliInvocation(
                for: .psql, fileURL: script, mysqlClient: nil,
                inheritedEnvironment: ProcessInfo.processInfo.environment, systemTrustRoots: noRoots
            )
        // The password file: libpq finds its line by the profile's host and
        // the tunnel's port, although it dials 127.0.0.1.
        defer { invocation.removeTemporaryFiles() }
        let port = try #require(invocation.tunnelPort)
        defer { port.close() }
        #expect(value(after: "-p", in: invocation.arguments) == String(port.port))
        #expect(value(after: "-h", in: invocation.arguments) == "postgres16")
        #expect(invocation.environment["PGHOSTADDR"] == "127.0.0.1")
        #expect(invocation.environment["PGPASSWORD"] == nil)

        // psql is not installed on every machine that runs the suite; the
        // checks above still cover the wiring there.
        guard let psql = SQLCLIImporter.findExecutable(.psql) else { return }
        let process = Process()
        process.executableURL = psql
        process.arguments = invocation.arguments + ["-At"]
        process.environment = invocation.environment
        let input = try FileHandle(forReadingFrom: script)
        defer { try? input.close() }
        process.standardInput = input
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        port.admit(process.processIdentifier)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        #expect(process.terminationStatus == 0, "\(text)")
        #expect(text.contains("through-tunnel"))
    }
}
