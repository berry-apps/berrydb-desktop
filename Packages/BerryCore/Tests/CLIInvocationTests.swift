import BerryDriverKit
import Foundation
import Testing
@testable import BerryCore

@Suite("CLI invocation endpoint and TLS")
struct CLIInvocationTests {
    private let file = URL(fileURLWithPath: "/tmp/dump.sql")
    private let rootsFile = URL(fileURLWithPath: "/tmp/roots.pem")

    private struct UnexpectedExport: Error {}

    /// For profiles that need no exported roots: an export would be a bug.
    private func noRoots() throws -> URL {
        throw UnexpectedExport()
    }

    private func postgres(
        host: String = "db.internal.example",
        port: Int? = 5433,
        password: String? = "s3cret",
        tlsMode: TLSMode = .prefer,
        caCertPath: String? = nil,
        clientCertPath: String? = nil,
        clientKeyPath: String? = nil,
        tunneled: Bool = false
    ) -> ConnectionConfig {
        ConnectionConfig(
            driver: .postgres, name: "pg",
            host: host, port: port,
            username: "app", password: password, database: "appdb",
            tlsMode: tlsMode, caCertPath: caCertPath,
            clientCertPath: clientCertPath, clientKeyPath: clientKeyPath,
            ssh: tunneled
                ? SSHConfig(host: "bastion.example", username: "ops", password: "ssh-pass", keyPassphrase: "key-pass")
                : nil
        )
    }

    private func value(after flag: String, in args: [String]) -> String? {
        guard let index = args.firstIndex(of: flag), args.indices.contains(index + 1) else { return nil }
        return args[index + 1]
    }

    @Test("Without a tunnel the endpoint is the profile's host and port", arguments: [CLIExecutable.psql, .pg_restore])
    func directEndpoint(executable: CLIExecutable) throws {
        let invocation = try SQLCLIImporter.invocation(
            for: executable, fileURL: file, config: postgres(),
            tunnelLocalPort: nil, inheritedEnvironment: ["PGHOSTADDR": "10.9.9.9"], systemTrustRoots: noRoots
        )
        #expect(value(after: "-h", in: invocation.arguments) == "db.internal.example")
        #expect(value(after: "-p", in: invocation.arguments) == "5433")
        #expect(invocation.environment["PGHOSTADDR"] == nil)
    }

    @Test("Through a tunnel libpq dials the local port and keeps the original host name", arguments: [CLIExecutable.psql, .pg_restore])
    func tunneledEndpoint(executable: CLIExecutable) throws {
        let invocation = try SQLCLIImporter.invocation(
            for: executable, fileURL: file, config: postgres(tunneled: true),
            tunnelLocalPort: 61_234, inheritedEnvironment: [:], systemTrustRoots: noRoots
        )
        #expect(value(after: "-h", in: invocation.arguments) == "db.internal.example")
        #expect(value(after: "-p", in: invocation.arguments) == "61234")
        #expect(invocation.environment["PGHOSTADDR"] == "127.0.0.1")
    }

    @Test("Through a tunnel without a profile port the local port is still used")
    func tunneledEndpointWithoutPort() throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .psql, fileURL: file, config: postgres(port: nil, tunneled: true),
            tunnelLocalPort: 61_235, inheritedEnvironment: [:], systemTrustRoots: noRoots
        )
        #expect(value(after: "-p", in: invocation.arguments) == "61235")
    }

    @Test("mysql through a tunnel dials 127.0.0.1 over TCP at the local port")
    func mysqlTunneled() throws {
        let config = ConnectionConfig(
            driver: .mysql, name: "my", host: "mysql.internal.example", port: 3306,
            username: "root", password: "pw", database: "appdb",
            ssh: SSHConfig(host: "bastion.example", username: "ops")
        )
        let invocation = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file, config: config,
            tunnelLocalPort: 61_236, inheritedEnvironment: [:], systemTrustRoots: noRoots
        )
        #expect(value(after: "-h", in: invocation.arguments) == "127.0.0.1")
        #expect(value(after: "-P", in: invocation.arguments) == "61236")
        #expect(invocation.environment["MYSQL_PWD"] == "pw")
    }

    @Test("mysql never exports the keychain's roots, whatever the profile's TLS mode")
    func mysqlExportsNoRoots() throws {
        let config = ConnectionConfig(
            driver: .mysql, name: "my", host: "mysql.internal.example", port: 3306,
            username: "root", database: "appdb", tlsMode: .verifyFull
        )
        let invocation = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file, config: config,
            tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots
        )
        #expect(invocation.temporaryFiles.isEmpty)
    }

    @Test("mysql without a tunnel uses the profile's host and port")
    func mysqlDirect() throws {
        let config = ConnectionConfig(
            driver: .mysql, name: "my", host: "mysql.internal.example", port: 3307,
            username: "root", database: "appdb"
        )
        let invocation = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file, config: config,
            tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots
        )
        #expect(value(after: "-h", in: invocation.arguments) == "mysql.internal.example")
        #expect(value(after: "-P", in: invocation.arguments) == "3307")
        #expect(invocation.environment["MYSQL_PWD"] == nil)
    }

    @Test("mysql reads no option file and no login path file, so only the profile decides the connection")
    func mysqlIgnoresOptionFiles() throws {
        let config = ConnectionConfig(
            driver: .mysql, name: "my", host: "mysql.internal.example", port: 3306,
            username: "root", database: "appdb"
        )
        let invocation = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file, config: config,
            tunnelLocalPort: nil, inheritedEnvironment: ["MYSQL_TEST_LOGIN_FILE": "/elsewhere/.mylogin.cnf"],
            systemTrustRoots: noRoots
        )
        #expect(invocation.arguments.first == "--no-defaults")
        #expect(invocation.environment["MYSQL_TEST_LOGIN_FILE"] == "/dev/null")
    }

    @Test("mysql connects over TCP even when the profile host is localhost")
    func mysqlForcesTCP() throws {
        let config = ConnectionConfig(
            driver: .mysql, name: "my", host: "localhost", port: 3306,
            username: "root", database: "appdb"
        )
        let invocation = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file, config: config,
            tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots
        )
        #expect(invocation.arguments.contains("--protocol=TCP"))
        #expect(invocation.arguments.last == "appdb")
    }

    @Test("Inherited MySQL client variables are removed, an inherited password included")
    func mysqlDropsInheritedVariables() throws {
        let config = ConnectionConfig(
            driver: .mysql, name: "my", host: "mysql.internal.example", port: 3306,
            username: "root", database: "appdb"
        )
        let inherited = [
            "MYSQL_HOST": "other.example", "MYSQL_TCP_PORT": "3310", "MYSQL_PWD": "inherited",
            "MYSQL_UNIX_PORT": "/tmp/other.sock", "MYSQL_GROUP_SUFFIX": "_other",
            "LIBMYSQL_ENABLE_CLEARTEXT_PLUGIN": "1", "LIBMYSQL_PLUGINS": "evil", "LIBMYSQL_PLUGIN_DIR": "/tmp/plugins",
            "MARIADB_HOST": "other.example",
            "PATH": "/usr/bin",
        ]
        let invocation = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file, config: config,
            tunnelLocalPort: nil, inheritedEnvironment: inherited, systemTrustRoots: noRoots
        )
        let remaining = invocation.environment.keys.filter {
            $0.hasPrefix("MYSQL") || $0.hasPrefix("LIBMYSQL") || $0.hasPrefix("MARIADB")
        }
        #expect(remaining.sorted() == ["MYSQL_TEST_LOGIN_FILE"])
        #expect(invocation.environment["PATH"] == "/usr/bin")
    }

    @Test("sqlite3 opens the profile's file path")
    func sqlitePath() throws {
        let config = ConnectionConfig(driver: .sqlite, name: "lite", filePath: "/tmp/target.db")
        let invocation = try SQLCLIImporter.invocation(
            for: .sqlite3, fileURL: file, config: config,
            tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots
        )
        #expect(invocation.arguments == ["/tmp/target.db"])
    }

    @Test("Passwords and SSH secrets travel in no argument", arguments: [CLIExecutable.psql, .pg_restore])
    func noSecretsInArguments(executable: CLIExecutable) throws {
        let invocation = try SQLCLIImporter.invocation(
            for: executable, fileURL: file, config: postgres(tunneled: true),
            tunnelLocalPort: 61_237, inheritedEnvironment: [:], systemTrustRoots: noRoots
        )
        for secret in ["s3cret", "ssh-pass", "key-pass"] {
            #expect(!invocation.arguments.contains { $0.contains(secret) })
        }
        #expect(invocation.environment["PGPASSWORD"] == "s3cret")
        #expect(!invocation.environment.values.contains("ssh-pass"))
        #expect(!invocation.environment.values.contains("key-pass"))
    }

    @Test(
        "The profile's TLS mode becomes PGSSLMODE, overriding an inherited one",
        arguments: [
            (TLSMode.disable, "disable"),
            (.prefer, "prefer"),
            (.require, "require"),
            (.verifyFull, "verify-full"),
        ]
    )
    func sslMode(mode: TLSMode, expected: String) throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .psql, fileURL: file, config: postgres(tlsMode: mode),
            tunnelLocalPort: nil, inheritedEnvironment: ["PGSSLMODE": "allow"], systemTrustRoots: { rootsFile }
        )
        #expect(invocation.environment["PGSSLMODE"] == expected)
    }

    @Test("verify-ca with a custom CA passes the CA file to libpq")
    func verifyCAWithCustomCA() throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .psql, fileURL: file, config: postgres(tlsMode: .verifyCA, caCertPath: "/certs/ca.pem"),
            tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots
        )
        #expect(invocation.environment["PGSSLMODE"] == "verify-ca")
        #expect(invocation.environment["PGSSLROOTCERT"] == "/certs/ca.pem")
    }

    @Test("verify-ca without a custom CA stays verify-ca against the keychain's roots")
    func verifyCAWithSystemRoots() throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .psql, fileURL: file, config: postgres(tlsMode: .verifyCA),
            tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: { rootsFile }
        )
        #expect(invocation.environment["PGSSLMODE"] == "verify-ca")
        #expect(invocation.environment["PGSSLROOTCERT"] == rootsFile.path)
        #expect(invocation.temporaryFiles == [rootsFile])
    }

    @Test("verify-full without a custom CA verifies against the keychain's roots", arguments: [CLIExecutable.psql, .pg_restore])
    func verifyFullWithSystemRoots(executable: CLIExecutable) throws {
        let invocation = try SQLCLIImporter.invocation(
            for: executable, fileURL: file, config: postgres(tlsMode: .verifyFull),
            tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: { rootsFile }
        )
        #expect(invocation.environment["PGSSLMODE"] == "verify-full")
        #expect(invocation.environment["PGSSLROOTCERT"] == rootsFile.path)
        #expect(invocation.temporaryFiles == [rootsFile])
    }

    @Test("A failed export of the roots stops the run instead of connecting unverified")
    func failedExportThrows() {
        #expect(throws: KeychainTrustRoots.ExportError.self) {
            try SQLCLIImporter.invocation(
                for: .psql, fileURL: file, config: postgres(tlsMode: .verifyFull),
                tunnelLocalPort: nil, inheritedEnvironment: [:],
                systemTrustRoots: { throw KeychainTrustRoots.ExportError.noTrustedRoots }
            )
        }
    }

    @Test("Inherited libpq variables are removed, so only the profile decides the connection")
    func dropsInheritedLibpqVariables() throws {
        let inherited = [
            "PGSERVICE": "elsewhere", "PGSERVICEFILE": "/etc/pg_service.conf",
            "PGSSLSNI": "0", "PGSSLCRL": "/crl.pem", "PGREQUIREAUTH": "password",
            "PGPASSWORD": "inherited", "PGHOST": "other.example", "PGDATABASE": "otherdb",
            "PATH": "/usr/bin",
        ]
        let invocation = try SQLCLIImporter.invocation(
            for: .pg_restore, fileURL: file, config: postgres(password: nil),
            tunnelLocalPort: nil, inheritedEnvironment: inherited, systemTrustRoots: noRoots
        )
        #expect(invocation.environment.keys.filter { $0.hasPrefix("PG") }.sorted() == ["PGSSLMODE"])
        #expect(invocation.environment["PATH"] == "/usr/bin")
    }

    @Test("Modes that do not verify leave no root certificate, even an inherited one", arguments: [TLSMode.prefer, .require])
    func noRootCertWithoutVerification(mode: TLSMode) throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .psql, fileURL: file, config: postgres(tlsMode: mode, caCertPath: "/certs/ca.pem"),
            tunnelLocalPort: nil, inheritedEnvironment: ["PGSSLROOTCERT": "/elsewhere/ca.pem"], systemTrustRoots: noRoots
        )
        #expect(invocation.environment["PGSSLROOTCERT"] == nil)
    }

    @Test("A client certificate is passed only with both files and TLS enabled")
    func clientIdentity() throws {
        let withBoth = try SQLCLIImporter.invocation(
            for: .pg_restore, fileURL: file,
            config: postgres(tlsMode: .require, clientCertPath: "/certs/client.pem", clientKeyPath: "/certs/client.key"),
            tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots
        )
        #expect(withBoth.environment["PGSSLCERT"] == "/certs/client.pem")
        #expect(withBoth.environment["PGSSLKEY"] == "/certs/client.key")

        let certOnly = try SQLCLIImporter.invocation(
            for: .pg_restore, fileURL: file,
            config: postgres(tlsMode: .require, clientCertPath: "/certs/client.pem"),
            tunnelLocalPort: nil, inheritedEnvironment: ["PGSSLCERT": "/elsewhere/c.pem", "PGSSLKEY": "/elsewhere/c.key"], systemTrustRoots: noRoots
        )
        #expect(certOnly.environment["PGSSLCERT"] == nil)
        #expect(certOnly.environment["PGSSLKEY"] == nil)

        let disabled = try SQLCLIImporter.invocation(
            for: .pg_restore, fileURL: file,
            config: postgres(tlsMode: .disable, clientCertPath: "/certs/client.pem", clientKeyPath: "/certs/client.key"),
            tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots
        )
        #expect(disabled.environment["PGSSLCERT"] == nil)
        #expect(disabled.environment["PGSSLKEY"] == nil)
    }

    @Test("pg_restore runs in the C locale and keeps the restore options")
    func pgRestoreOptions() throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .pg_restore, fileURL: file, config: postgres(),
            tunnelLocalPort: nil, inheritedEnvironment: ["LC_ALL": "de_DE.UTF-8"],
            clean: true, skipOwnershipAndPrivileges: true, systemTrustRoots: noRoots
        )
        #expect(invocation.environment["LC_ALL"] == "C")
        #expect(invocation.arguments.contains("--clean"))
        #expect(invocation.arguments.contains("--no-owner"))
    }

    @Test("Unrelated inherited variables are kept")
    func keepsInheritedEnvironment() throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .psql, fileURL: file, config: postgres(),
            tunnelLocalPort: nil, inheritedEnvironment: ["PATH": "/usr/bin", "HOME": "/Users/test"], systemTrustRoots: noRoots
        )
        #expect(invocation.environment["PATH"] == "/usr/bin")
        #expect(invocation.environment["HOME"] == "/Users/test")
    }

    @Test("A tunnel swaps the endpoint to its local port and drops the SSH settings")
    func throughTunnel() {
        let original = postgres(tunneled: true)
        let effective = original.throughTunnel(localPort: 61_238)
        #expect(effective.host == "127.0.0.1")
        #expect(effective.port == 61_238)
        #expect(effective.ssh == nil)
        #expect(effective.password == "s3cret")

        let direct = postgres().throughTunnel(localPort: nil)
        #expect(direct.host == "db.internal.example")
        #expect(direct.port == 5433)
    }
}

@Suite("mysql client flavour")
struct MySQLClientFlavorTests {
    @Test(
        "The --version line tells the Oracle MySQL client from MariaDB's",
        arguments: [
            ("/opt/homebrew/opt/mysql-client@8.4/bin/mysql  Ver 8.4.13 for macos27.2 on arm64 (Homebrew)", MySQLClientFlavor.oracle),
            ("mysql  Ver 8.0.40 for macos14 on arm64 (Homebrew)", .oracle),
            ("mysql  Ver 9.5.0 for macos15 on arm64 (Homebrew)", .oracle),
            ("mysql  Ver 15.1 Distrib 10.11.20-MariaDB, for debian-linux-gnu (aarch64) using  EditLine wrapper", .mariaDB),
            ("mariadb from 11.4.14-MariaDB, client 15.2 for debian-linux-gnu (aarch64) using  EditLine wrapper", .mariaDB),
            ("/tmp/mysql from 11.4.14-MariaDB, client 15.2 for debian-linux-gnu (aarch64) using  EditLine wrapper", .mariaDB),
        ]
    )
    func recognised(line: String, flavor: MySQLClientFlavor) {
        #expect(MySQLClientFlavor(versionOutput: line) == flavor)
    }

    @Test(
        "Output that names neither client, or a client older than MySQL 8.0, is not guessed",
        arguments: ["", "mysql: command not found", "mysql  Ver 14.14 Distrib 5.7.44, for osx10.19 (x86_64) using  EditLine wrapper"]
    )
    func unrecognised(line: String) {
        #expect(MySQLClientFlavor(versionOutput: line) == nil)
    }
}
