import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing
@testable import BerryCore

@Suite("CLI invocation endpoint and TLS")
struct CLIInvocationTests {
    private let file = URL(fileURLWithPath: "/tmp/dump.sql")
    private let rootsFile = URL(fileURLWithPath: "/tmp/roots.pem")
    /// Receives the password file of every invocation with a password,
    /// which the profiles below have unless a test says otherwise.
    private let passwords = PasswordFileRecorder()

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

    private func mysql(
        host: String = "mysql.internal.example",
        password: String? = "s3cret",
        database: String = "appdb",
        tlsMode: TLSMode,
        caCertPath: String? = nil,
        clientCertPath: String? = nil,
        clientKeyPath: String? = nil,
        tunneled: Bool = false
    ) -> ConnectionConfig {
        ConnectionConfig(
            driver: .mysql, name: "my",
            host: host, port: 3306,
            username: "app", password: password, database: database,
            tlsMode: tlsMode, caCertPath: caCertPath,
            clientCertPath: clientCertPath, clientKeyPath: clientKeyPath,
            ssh: tunneled
                ? SSHConfig(host: "bastion.example", username: "ops", password: "ssh-pass", keyPassphrase: "key-pass")
                : nil
        )
    }

    /// psql is given the one certificate as its only root. The file is one of
    /// those removed after the run.
    @Test("A server known by its own certificate is checked by the client tools too")
    func knownServer() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let certificate = try TestCertificateAuthority.chain(ca.caPath)[0]
        let known = TrustedCertificate(certificate: certificate, authority: certificate, name: nil)
        let config = postgres(password: nil).recognised(as: .trusted([known]))

        let invocation = try SQLCLIImporter.invocation(
            for: .psql, fileURL: file, config: config, mysqlClient: nil, tunnelLocalPort: nil, inheritedEnvironment: [:],
            systemTrustRoots: noRoots, passwordFile: { _ in throw UnexpectedExport() })
        defer { invocation.removeTemporaryFiles() }

        #expect(invocation.environment["PGSSLMODE"] == "verify-ca")
        let roots = try #require(invocation.environment["PGSSLROOTCERT"])
        #expect(invocation.temporaryFiles.map(\.path) == [roots])
        #expect(try ServerTrust.certificates(inPEMFile: roots) == [certificate])
    }

    @Test("The file with the certificate goes when the tool is not started")
    func knownServerWithoutARun() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let certificate = try TestCertificateAuthority.chain(ca.caPath)[0]
        let known = TrustedCertificate(certificate: certificate, authority: certificate, name: nil)
        let config = postgres(password: "secret").recognised(as: .trusted([known]))
        func files() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))
        }
        var written: Set<String> = []
        let before = try files()

        #expect(throws: UnexpectedExport.self) {
            try SQLCLIImporter.invocation(
                for: .psql, fileURL: file, config: config, mysqlClient: nil, tunnelLocalPort: nil, inheritedEnvironment: [:],
                systemTrustRoots: noRoots,
                passwordFile: { _ in
                    // Other tests write files of their own meanwhile.
                    let folder = FileManager.default.temporaryDirectory
                    written = try files().subtracting(before).filter { name in
                        (try? ServerTrust.certificates(inPEMFile: folder.appendingPathComponent(name).path)) == [certificate]
                    }
                    throw UnexpectedExport()
                })
        }

        #expect(written.count == 1)
        #expect(try files().isDisjoint(with: written))
    }

    @Test("A certificate only BerryDB can check stops a client tool before it runs")
    func knownServerWithoutARoot() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let leaf = try ca.issue("leaf", subjectAltName: "DNS:db.internal.example")
        let certificate = try TestCertificateAuthority.chain(leaf.certPath)[0]
        let known = TrustedCertificate(certificate: certificate, authority: nil, name: "db.internal.example")
        let config = postgres(password: nil).recognised(as: .trusted([known]))

        #expect(throws: DriverError.self) {
            try SQLCLIImporter.invocation(
                for: .psql, fileURL: file, config: config, mysqlClient: nil, tunnelLocalPort: nil, inheritedEnvironment: [:],
                systemTrustRoots: noRoots, passwordFile: { _ in throw UnexpectedExport() })
        }
    }

    /// TLS options of a mysql invocation: everything from --ssl or
    /// --skip-ssl onwards that names TLS.
    private func tlsArguments(_ args: [String]) -> [String] {
        args.filter { $0.hasPrefix("--ssl") || $0.hasPrefix("--skip-ssl") }
    }

    private func value(after flag: String, in args: [String]) -> String? {
        guard let index = args.firstIndex(of: flag), args.indices.contains(index + 1) else { return nil }
        return args[index + 1]
    }

    @Test("Without a tunnel the endpoint is the profile's host and port", arguments: [CLIExecutable.psql, .pg_restore])
    func directEndpoint(executable: CLIExecutable) throws {
        let invocation = try SQLCLIImporter.invocation(
            for: executable, fileURL: file, config: postgres(),
            mysqlClient: nil, tunnelLocalPort: nil, inheritedEnvironment: ["PGHOSTADDR": "10.9.9.9"], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(value(after: "-h", in: invocation.arguments) == "db.internal.example")
        #expect(value(after: "-p", in: invocation.arguments) == "5433")
        #expect(invocation.environment["PGHOSTADDR"] == nil)
    }

    @Test("Through a tunnel libpq dials the local port and keeps the original host name", arguments: [CLIExecutable.psql, .pg_restore])
    func tunneledEndpoint(executable: CLIExecutable) throws {
        let invocation = try SQLCLIImporter.invocation(
            for: executable, fileURL: file, config: postgres(tunneled: true),
            mysqlClient: nil, tunnelLocalPort: 61_234, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(value(after: "-h", in: invocation.arguments) == "db.internal.example")
        #expect(value(after: "-p", in: invocation.arguments) == "61234")
        #expect(invocation.environment["PGHOSTADDR"] == "127.0.0.1")
    }

    @Test("Through a tunnel without a profile port the local port is still used")
    func tunneledEndpointWithoutPort() throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .psql, fileURL: file, config: postgres(port: nil, tunneled: true),
            mysqlClient: nil, tunnelLocalPort: 61_235, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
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
            for: .mysql, fileURL: file, config: config, mysqlClient: .oracle,
            tunnelLocalPort: 61_236, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(value(after: "-h", in: invocation.arguments) == "127.0.0.1")
        #expect(value(after: "-P", in: invocation.arguments) == "61236")
        #expect(invocation.environment["MYSQL_PWD"] == nil)
        #expect(passwords.texts == ["[client]\npassword=\"pw\"\n"])
    }

    @Test("mysql without a tunnel uses the profile's host and port")
    func mysqlDirect() throws {
        let config = ConnectionConfig(
            driver: .mysql, name: "my", host: "mysql.internal.example", port: 3307,
            username: "root", database: "appdb"
        )
        let invocation = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file, config: config, mysqlClient: .oracle,
            tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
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
            for: .mysql, fileURL: file, config: config, mysqlClient: .oracle,
            tunnelLocalPort: nil, inheritedEnvironment: ["MYSQL_TEST_LOGIN_FILE": "/elsewhere/.mylogin.cnf"],
            systemTrustRoots: noRoots, passwordFile: passwords.write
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
            for: .mysql, fileURL: file, config: config, mysqlClient: .oracle,
            tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(invocation.arguments.contains("--protocol=TCP"))
        #expect(invocation.arguments.last == "--database=appdb")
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
            for: .mysql, fileURL: file, config: config, mysqlClient: .oracle,
            tunnelLocalPort: nil, inheritedEnvironment: inherited, systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        let remaining = invocation.environment.keys.filter {
            $0.hasPrefix("MYSQL") || $0.hasPrefix("LIBMYSQL") || $0.hasPrefix("MARIADB")
        }
        #expect(remaining.sorted() == ["MYSQL_TEST_LOGIN_FILE"])
        #expect(invocation.environment["PATH"] == "/usr/bin")
    }

    // MARK: - mysql TLS, Oracle client

    @Test(
        "Oracle mysql gets the profile's TLS mode as --ssl-mode, with or without a tunnel or a CA file",
        arguments: [
            (TLSMode.disable, "--ssl-mode=DISABLED"),
            (.prefer, "--ssl-mode=PREFERRED"),
            (.require, "--ssl-mode=REQUIRED"),
            (.verifyCA, "--ssl-mode=VERIFY_CA"),
            (.verifyFull, "--ssl-mode=VERIFY_IDENTITY"),
        ],
        [(false, nil), (true, nil), (false, "/certs/ca.pem"), (true, "/certs/ca.pem")] as [(Bool, String?)]
    )
    func oracleSSLMode(mode: (TLSMode, String), endpoint: (tunneled: Bool, caCertPath: String?)) throws {
        if mode.0 == .verifyCA && endpoint.caCertPath == nil { return }
        let tunneled = endpoint.tunneled
        let invocation = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file, config: mysql(tlsMode: mode.0, caCertPath: endpoint.caCertPath, tunneled: tunneled),
            mysqlClient: .oracle,
            tunnelLocalPort: tunneled ? 61_240 : nil, inheritedEnvironment: [:], systemTrustRoots: { rootsFile }, passwordFile: passwords.write
        )
        #expect(invocation.arguments.filter { $0.hasPrefix("--ssl-mode=") } == [mode.1])
        #expect(value(after: "-h", in: invocation.arguments) == (tunneled ? "127.0.0.1" : "mysql.internal.example"))
    }

    @Test("Oracle mysql in a verifying mode checks against the profile's CA file", arguments: [TLSMode.verifyCA, .verifyFull], [false, true])
    func oracleVerifyWithCustomCA(mode: TLSMode, tunneled: Bool) throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file, config: mysql(tlsMode: mode, caCertPath: "/certs/ca.pem", tunneled: tunneled),
            mysqlClient: .oracle,
            tunnelLocalPort: tunneled ? 61_241 : nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(invocation.arguments.contains("--ssl-ca=/certs/ca.pem"))
        #expect(invocation.temporaryFiles == [passwords.url])
    }

    @Test("Oracle mysql under verify-full without a CA file checks against the keychain's roots", arguments: [false, true])
    func oracleVerifyWithSystemRoots(tunneled: Bool) throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file, config: mysql(tlsMode: .verifyFull, tunneled: tunneled),
            mysqlClient: .oracle,
            tunnelLocalPort: tunneled ? 61_242 : nil, inheritedEnvironment: [:], systemTrustRoots: { rootsFile }, passwordFile: passwords.write
        )
        #expect(invocation.arguments.contains("--ssl-ca=\(rootsFile.path)"))
        #expect(invocation.temporaryFiles == [rootsFile, passwords.url])
    }

    @Test(
        "Modes that do not verify pass no CA to mysql and export no roots, even with a CA file in the profile",
        arguments: [TLSMode.disable, .prefer, .require], [MySQLClientFlavor.oracle, .mariaDB]
    )
    func mysqlNoCAWithoutVerification(mode: TLSMode, flavor: MySQLClientFlavor) throws {
        if flavor == .mariaDB && mode == .require { return }
        let invocation = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file, config: mysql(tlsMode: mode, caCertPath: "/certs/ca.pem"),
            mysqlClient: flavor,
            tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(!invocation.arguments.contains { $0.hasPrefix("--ssl-ca") })
        #expect(invocation.temporaryFiles == [passwords.url])
    }

    @Test("A failed export of the roots stops a verifying mysql run", arguments: [MySQLClientFlavor.oracle, .mariaDB])
    func mysqlFailedExportThrows(flavor: MySQLClientFlavor) {
        #expect(throws: KeychainTrustRoots.ExportError.self) {
            try SQLCLIImporter.invocation(
                for: .mysql, fileURL: file, config: mysql(tlsMode: .verifyFull),
                mysqlClient: flavor,
                tunnelLocalPort: nil, inheritedEnvironment: [:],
                systemTrustRoots: { throw KeychainTrustRoots.ExportError.noTrustedRoots }, passwordFile: passwords.write
            )
        }
    }

    @Test("mysql gets a client certificate only with both files and TLS enabled", arguments: [MySQLClientFlavor.oracle, .mariaDB])
    func mysqlClientIdentity(flavor: MySQLClientFlavor) throws {
        let withBoth = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file,
            config: mysql(tlsMode: .verifyFull, caCertPath: "/certs/ca.pem", clientCertPath: "/certs/client.pem", clientKeyPath: "/certs/client.key"),
            mysqlClient: flavor,
            tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(withBoth.arguments.contains("--ssl-cert=/certs/client.pem"))
        #expect(withBoth.arguments.contains("--ssl-key=/certs/client.key"))

        let certOnly = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file,
            config: mysql(tlsMode: .verifyFull, caCertPath: "/certs/ca.pem", clientCertPath: "/certs/client.pem"),
            mysqlClient: flavor,
            tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(!certOnly.arguments.contains { $0.hasPrefix("--ssl-cert") || $0.hasPrefix("--ssl-key") })

        let disabled = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file,
            config: mysql(tlsMode: .disable, clientCertPath: "/certs/client.pem", clientKeyPath: "/certs/client.key"),
            mysqlClient: flavor,
            tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(!disabled.arguments.contains { $0.hasPrefix("--ssl-cert") || $0.hasPrefix("--ssl-key") })
    }

    @Test("mysql options come before the database name, and the option file option stays first", arguments: [MySQLClientFlavor.oracle, .mariaDB])
    func mysqlArgumentOrder(flavor: MySQLClientFlavor) throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file, config: mysql(tlsMode: .verifyFull, caCertPath: "/certs/ca.pem"),
            mysqlClient: flavor,
            tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(invocation.arguments.first == "--defaults-file=\(passwords.url.path)")
        #expect(invocation.arguments.last == "--database=appdb")
    }

    @Test("mysql passwords, SSH secrets and the key passphrase travel in no argument", arguments: [MySQLClientFlavor.oracle, .mariaDB])
    func mysqlNoSecretsInArguments(flavor: MySQLClientFlavor) throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file,
            config: mysql(tlsMode: .prefer, clientCertPath: "/certs/client.pem", clientKeyPath: "/certs/client.key", tunneled: true),
            mysqlClient: flavor,
            tunnelLocalPort: 61_243, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        for secret in ["s3cret", "ssh-pass", "key-pass"] {
            #expect(!invocation.arguments.contains { $0.contains(secret) })
        }
        #expect(invocation.environment["MYSQL_PWD"] == nil)
        #expect(!invocation.environment.values.contains { $0.contains("s3cret") })
        #expect(passwords.texts == ["[client]\npassword=\"s3cret\"\n"])
        #expect(!invocation.environment.values.contains("ssh-pass"))
        #expect(!invocation.environment.values.contains("key-pass"))
    }

    @Test(
        "An unidentified mysql client runs with no TLS options when the profile does not require TLS",
        arguments: [TLSMode.disable, .prefer]
    )
    func mysqlUnknownClientWithoutRequiredTLS(mode: TLSMode) throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file,
            config: mysql(tlsMode: mode, caCertPath: "/certs/ca.pem", clientCertPath: "/certs/client.pem", clientKeyPath: "/certs/client.key"),
            mysqlClient: nil,
            tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(Array(invocation.arguments.prefix(2)) == ["--defaults-file=\(passwords.url.path)", "--protocol=TCP"])
        #expect(tlsArguments(invocation.arguments).isEmpty)
        #expect(invocation.environment["MYSQL_TEST_LOGIN_FILE"] == "/dev/null")
        #expect(invocation.temporaryFiles == [passwords.url])
    }

    @Test(
        "An unidentified mysql client is not run when the profile requires TLS, and no roots are exported",
        arguments: [TLSMode.require, .verifyCA, .verifyFull]
    )
    func mysqlUnknownClientThrows(mode: TLSMode) {
        #expect(throws: MySQLClientTLSError.unrecognizedClient) {
            try SQLCLIImporter.invocation(
                for: .mysql, fileURL: file, config: mysql(tlsMode: mode, caCertPath: "/certs/ca.pem"),
                mysqlClient: nil,
                tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
            )
        }
    }

    @Test(
        "A database name that looks like an option stays the database name",
        arguments: [(MySQLClientFlavor.oracle, "--ssl-mode=DISABLED"), (.mariaDB, "--skip-ssl")]
    )
    func mysqlDatabaseNameIsNotAnOption(flavor: MySQLClientFlavor, database: String) throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file,
            config: mysql(database: database, tlsMode: .verifyFull, caCertPath: "/certs/ca.pem"),
            mysqlClient: flavor,
            tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(!invocation.arguments.contains(database))
        #expect(invocation.arguments.last == "--database=\(database)")
        let expected = flavor == .oracle
            ? ["--ssl-mode=VERIFY_IDENTITY", "--ssl-ca=/certs/ca.pem"]
            : ["--ssl", "--ssl-verify-server-cert", "--ssl-ca=/certs/ca.pem"]
        #expect(tlsArguments(invocation.arguments) == expected)
    }

    // MARK: - mysql TLS, MariaDB client

    @Test("MariaDB's client with TLS disabled skips TLS", arguments: [false, true])
    func mariaDBDisable(tunneled: Bool) throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file, config: mysql(tlsMode: .disable, tunneled: tunneled),
            mysqlClient: .mariaDB,
            tunnelLocalPort: tunneled ? 61_244 : nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(tlsArguments(invocation.arguments) == ["--skip-ssl"])
    }

    @Test("MariaDB's client under prefer tries TLS without verifying", arguments: [false, true])
    func mariaDBPrefer(tunneled: Bool) throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file, config: mysql(tlsMode: .prefer, tunneled: tunneled),
            mysqlClient: .mariaDB,
            tunnelLocalPort: tunneled ? 61_245 : nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(tlsArguments(invocation.arguments) == ["--ssl", "--skip-ssl-verify-server-cert"])
    }

    @Test(
        "MariaDB's client cannot honour require, so the run stops before any export",
        arguments: [(false, nil), (true, nil), (false, "/certs/ca.pem"), (true, "/certs/ca.pem")] as [(Bool, String?)]
    )
    func mariaDBRefusesRequire(endpoint: (tunneled: Bool, caCertPath: String?)) {
        let (tunneled, caCertPath) = endpoint
        #expect(throws: MySQLClientTLSError.requireUnsupportedByMariaDB) {
            try SQLCLIImporter.invocation(
                for: .mysql, fileURL: file, config: mysql(tlsMode: .require, caCertPath: caCertPath, tunneled: tunneled),
                mysqlClient: .mariaDB,
                tunnelLocalPort: tunneled ? 61_246 : nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
            )
        }
    }

    @Test("MariaDB's client under verify-ca checks the certificate, also through a tunnel", arguments: [false, true])
    func mariaDBVerifyCA(tunneled: Bool) throws {
        let custom = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file, config: mysql(tlsMode: .verifyCA, caCertPath: "/certs/ca.pem", tunneled: tunneled),
            mysqlClient: .mariaDB,
            tunnelLocalPort: tunneled ? 61_248 : nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(tlsArguments(custom.arguments) == ["--ssl", "--ssl-verify-server-cert", "--ssl-ca=/certs/ca.pem"])
    }

    @Test("MariaDB's client under verify-full checks the certificate and the host name")
    func mariaDBVerifyFull() throws {
        let custom = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file, config: mysql(tlsMode: .verifyFull, caCertPath: "/certs/ca.pem"),
            mysqlClient: .mariaDB,
            tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(tlsArguments(custom.arguments) == ["--ssl", "--ssl-verify-server-cert", "--ssl-ca=/certs/ca.pem"])
        #expect(value(after: "-h", in: custom.arguments) == "mysql.internal.example")

        let system = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file, config: mysql(tlsMode: .verifyFull),
            mysqlClient: .mariaDB,
            tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: { rootsFile }, passwordFile: passwords.write
        )
        #expect(tlsArguments(system.arguments) == ["--ssl", "--ssl-verify-server-cert", "--ssl-ca=\(rootsFile.path)"])
        #expect(system.temporaryFiles == [rootsFile, passwords.url])
    }

    @Test(
        "MariaDB's client skips the host name check on 127.0.0.1 and ::1, so verify-full there stops before any export",
        arguments: [("mysql.internal.example", true), ("127.0.0.1", false), ("::1", false)]
    )
    func mariaDBVerifyFullOnLoopback(host: String, tunneled: Bool) {
        #expect(throws: MySQLClientTLSError.hostCheckSkippedByMariaDB) {
            try SQLCLIImporter.invocation(
                for: .mysql, fileURL: file, config: mysql(host: host, tlsMode: .verifyFull, tunneled: tunneled),
                mysqlClient: .mariaDB,
                tunnelLocalPort: tunneled ? 61_247 : nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
            )
        }
    }

    @Test("Oracle mysql keeps verify-full on 127.0.0.1, since it checks the certificate against that address")
    func oracleVerifyFullOnLoopback() throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .mysql, fileURL: file, config: mysql(host: "127.0.0.1", tlsMode: .verifyFull, caCertPath: "/certs/ca.pem"),
            mysqlClient: .oracle,
            tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(invocation.arguments.contains("--ssl-mode=VERIFY_IDENTITY"))
    }

    @Test(
        "libpq reads the database name only as a name, never as a connection string",
        arguments: [CLIExecutable.psql, .pg_restore],
        [
            ("appdb", "dbname='appdb'"),
            ("host=10.9.9.9 sslmode=disable", "dbname='host=10.9.9.9 sslmode=disable'"),
            ("postgresql://10.9.9.9/x", "dbname='postgresql://10.9.9.9/x'"),
            ("it's", #"dbname='it\'s'"#),
            (#"back\slash"#, #"dbname='back\\slash'"#),
            // A quote or backslash followed by a combining mark is one
            // `Character`, which does not equal the quote or backslash,
            // while libpq reads the quote on its own and would end the
            // value there (see `libpqDatabaseConninfo`). Both are escaped;
            // a mark at the start of the name needs no escape.
            ("x'\u{0301} host=10.9.9.9", "dbname='x\\'\u{0301} host=10.9.9.9'"),
            ("x\\\u{0301}", "dbname='x\\\\\u{0301}'"),
            ("\u{0301}x", "dbname='\u{0301}x'"),
        ]
    )
    func postgresDatabaseIsQuoted(executable: CLIExecutable, database: (name: String, expected: String)) throws {
        let config = ConnectionConfig(
            driver: .postgres, name: "pg", host: "db.internal.example", port: 5432,
            username: "app", database: database.name, tlsMode: .disable
        )
        let invocation = try SQLCLIImporter.invocation(
            for: executable, fileURL: file, config: config,
            mysqlClient: nil, tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(value(after: "-d", in: invocation.arguments) == database.expected)
    }

    @Test(
        "Without a profile user the clients log in as the driver does, not as the OS user",
        arguments: [(CLIExecutable.psql, "-U", "postgres"), (.pg_restore, "-U", "postgres"), (.mysql, "-u", "root")]
    )
    func defaultUserMatchesDriver(executable: CLIExecutable, flag: String, user: String) throws {
        let config = ConnectionConfig(
            driver: executable == .mysql ? .mysql : .postgres, name: "db",
            host: "db.internal.example", port: 5432, database: "appdb", tlsMode: .disable
        )
        let invocation = try SQLCLIImporter.invocation(
            for: executable, fileURL: file, config: config,
            mysqlClient: executable == .mysql ? .oracle : nil,
            tunnelLocalPort: nil, inheritedEnvironment: ["USER": "someone", "PGUSER": "someone"], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(value(after: flag, in: invocation.arguments) == user)
    }

    @Test("sqlite3 opens the profile's file path")
    func sqlitePath() throws {
        let config = ConnectionConfig(driver: .sqlite, name: "lite", filePath: "/tmp/target.db")
        let invocation = try SQLCLIImporter.invocation(
            for: .sqlite3, fileURL: file, config: config,
            mysqlClient: nil, tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(invocation.arguments == ["-bail", "-safe", "/tmp/target.db"])
    }

    @Test("Passwords and SSH secrets travel in no argument", arguments: [CLIExecutable.psql, .pg_restore])
    func noSecretsInArguments(executable: CLIExecutable) throws {
        let invocation = try SQLCLIImporter.invocation(
            for: executable, fileURL: file, config: postgres(tunneled: true),
            mysqlClient: nil, tunnelLocalPort: 61_237, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        for secret in ["s3cret", "ssh-pass", "key-pass"] {
            #expect(!invocation.arguments.contains { $0.contains(secret) })
        }
        #expect(invocation.environment["PGPASSWORD"] == nil)
        #expect(!invocation.environment.values.contains { $0.contains("s3cret") })
        #expect(invocation.environment["PGPASSFILE"] == passwords.url.path)
        #expect(passwords.texts == ["db.internal.example:61237:*:app:s3cret\n"])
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
            mysqlClient: nil, tunnelLocalPort: nil, inheritedEnvironment: ["PGSSLMODE": "allow"], systemTrustRoots: { rootsFile }, passwordFile: passwords.write
        )
        #expect(invocation.environment["PGSSLMODE"] == expected)
    }

    @Test("verify-ca with a custom CA passes the CA file to libpq")
    func verifyCAWithCustomCA() throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .psql, fileURL: file, config: postgres(tlsMode: .verifyCA, caCertPath: "/certs/ca.pem"),
            mysqlClient: nil, tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(invocation.environment["PGSSLMODE"] == "verify-ca")
        #expect(invocation.environment["PGSSLROOTCERT"] == "/certs/ca.pem")
    }

    @Test(
        "No tool runs under verify-ca without a CA file or under an unknown mode, and no file is written",
        arguments: [CLIExecutable.psql, .pg_restore, .mysql], [false, true]
    )
    func refusedTLSChoices(executable: CLIExecutable, isUnknown: Bool) {
        let mode: TLSMode = isUnknown ? .verifyFull : .verifyCA
        var config = executable == .mysql ? mysql(tlsMode: mode) : postgres(tlsMode: mode)
        config.hasUnknownTLSMode = isUnknown
        let refused = config
        #expect(throws: DriverError.self) {
            try SQLCLIImporter.invocation(
                for: executable, fileURL: file, config: refused,
                mysqlClient: .oracle, tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
            )
        }
        #expect(passwords.texts.isEmpty)
    }

    @Test("verify-full without a custom CA verifies against the keychain's roots", arguments: [CLIExecutable.psql, .pg_restore])
    func verifyFullWithSystemRoots(executable: CLIExecutable) throws {
        let invocation = try SQLCLIImporter.invocation(
            for: executable, fileURL: file, config: postgres(tlsMode: .verifyFull),
            mysqlClient: nil, tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: { rootsFile }, passwordFile: passwords.write
        )
        #expect(invocation.environment["PGSSLMODE"] == "verify-full")
        #expect(invocation.environment["PGSSLROOTCERT"] == rootsFile.path)
        #expect(invocation.temporaryFiles == [rootsFile, passwords.url])
    }

    @Test("A failed export of the roots stops the run instead of connecting unverified")
    func failedExportThrows() {
        #expect(throws: KeychainTrustRoots.ExportError.self) {
            try SQLCLIImporter.invocation(
                for: .psql, fileURL: file, config: postgres(tlsMode: .verifyFull),
                mysqlClient: nil, tunnelLocalPort: nil, inheritedEnvironment: [:],
                systemTrustRoots: { throw KeychainTrustRoots.ExportError.noTrustedRoots }, passwordFile: passwords.write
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
            mysqlClient: nil, tunnelLocalPort: nil, inheritedEnvironment: inherited, systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(invocation.environment.keys.filter { $0.hasPrefix("PG") }.sorted() == [
            "PGSSLCERT", "PGSSLCRL", "PGSSLKEY", "PGSSLMODE", "PGSSLROOTCERT",
        ])
        #expect(invocation.environment["PGSSLCRL"] == SQLCLIImporter.libpqAbsentFile)
        #expect(invocation.environment["PATH"] == "/usr/bin")
    }

    @Test("Modes that do not verify load no root certificate, even an inherited one", arguments: [TLSMode.prefer, .require])
    func noRootCertWithoutVerification(mode: TLSMode) throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .psql, fileURL: file, config: postgres(tlsMode: mode, caCertPath: "/certs/ca.pem"),
            mysqlClient: nil, tunnelLocalPort: nil, inheritedEnvironment: ["PGSSLROOTCERT": "/elsewhere/ca.pem"], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(invocation.environment["PGSSLROOTCERT"] == SQLCLIImporter.libpqAbsentFile)
    }

    @Test(
        "libpq reads no file from ~/.postgresql in any mode that uses TLS",
        arguments: [TLSMode.prefer, .require, .verifyCA, .verifyFull], [false, true]
    )
    func noImplicitHomeFiles(mode: TLSMode, withIdentity: Bool) throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .psql, fileURL: file,
            config: postgres(
                tlsMode: mode, caCertPath: "/certs/ca.pem",
                clientCertPath: withIdentity ? "/certs/client.pem" : nil,
                clientKeyPath: withIdentity ? "/certs/client.key" : nil
            ),
            mysqlClient: nil, tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        let environment = invocation.environment
        #expect(environment["PGSSLROOTCERT"] == (mode.verifiesCertificate ? "/certs/ca.pem" : SQLCLIImporter.libpqAbsentFile))
        #expect(environment["PGSSLCERT"] == (withIdentity ? "/certs/client.pem" : SQLCLIImporter.libpqAbsentFile))
        #expect(environment["PGSSLKEY"] == (withIdentity ? "/certs/client.key" : SQLCLIImporter.libpqAbsentFile))
        #expect(environment["PGSSLCRL"] == SQLCLIImporter.libpqAbsentFile)
    }

    @Test("A client certificate is passed only with both files and TLS enabled")
    func clientIdentity() throws {
        let withBoth = try SQLCLIImporter.invocation(
            for: .pg_restore, fileURL: file,
            config: postgres(tlsMode: .require, clientCertPath: "/certs/client.pem", clientKeyPath: "/certs/client.key"),
            mysqlClient: nil, tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(withBoth.environment["PGSSLCERT"] == "/certs/client.pem")
        #expect(withBoth.environment["PGSSLKEY"] == "/certs/client.key")

        let certOnly = try SQLCLIImporter.invocation(
            for: .pg_restore, fileURL: file,
            config: postgres(tlsMode: .require, clientCertPath: "/certs/client.pem"),
            mysqlClient: nil, tunnelLocalPort: nil, inheritedEnvironment: ["PGSSLCERT": "/elsewhere/c.pem", "PGSSLKEY": "/elsewhere/c.key"], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(certOnly.environment["PGSSLCERT"] == SQLCLIImporter.libpqAbsentFile)
        #expect(certOnly.environment["PGSSLKEY"] == SQLCLIImporter.libpqAbsentFile)

        let disabled = try SQLCLIImporter.invocation(
            for: .pg_restore, fileURL: file,
            config: postgres(tlsMode: .disable, clientCertPath: "/certs/client.pem", clientKeyPath: "/certs/client.key"),
            mysqlClient: nil, tunnelLocalPort: nil, inheritedEnvironment: [:], systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(disabled.environment["PGSSLCERT"] == nil)
        #expect(disabled.environment["PGSSLKEY"] == nil)
    }

    @Test("pg_restore runs in the C locale and keeps the restore options")
    func pgRestoreOptions() throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .pg_restore, fileURL: file, config: postgres(),
            mysqlClient: nil, tunnelLocalPort: nil, inheritedEnvironment: ["LC_ALL": "de_DE.UTF-8"],
            clean: true, skipOwnershipAndPrivileges: true, systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(invocation.environment["LC_ALL"] == "C")
        #expect(invocation.arguments.contains("--clean"))
        #expect(invocation.arguments.contains("--no-owner"))
    }

    @Test("psql runs in the C locale so its own error lines stay untranslated")
    func psqlRunsInCLocale() throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .psql, fileURL: file, config: postgres(),
            mysqlClient: nil, tunnelLocalPort: nil, inheritedEnvironment: ["LC_ALL": "fr_FR.UTF-8"],
            scriptOptions: CLIScriptOptions(stopOnError: false), systemTrustRoots: noRoots, passwordFile: passwords.write
        )
        #expect(invocation.environment["LC_ALL"] == "C")
    }

    @Test("Unrelated inherited variables are kept")
    func keepsInheritedEnvironment() throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .psql, fileURL: file, config: postgres(),
            mysqlClient: nil, tunnelLocalPort: nil, inheritedEnvironment: ["PATH": "/usr/bin", "HOME": "/Users/test"], systemTrustRoots: noRoots, passwordFile: passwords.write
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

    /// Writes an executable script standing in for a mysql binary. It prints
    /// `line` only when called with exactly `--no-defaults --version`, and
    /// reads stdin to its end, so a detection that left stdin open would hang.
    private func fakeClient(printing line: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("mysql")
        try """
        #!/bin/sh
        cat > /dev/null
        echo "noise on stderr" >&2
        if [ "$#" -eq 2 ] && [ "$1" = "--no-defaults" ] && [ "$2" = "--version" ]; then
          echo '\(line)'
        fi
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }

    @Test(
        "detect runs the client with --no-defaults --version and reads its flavour",
        arguments: [
            ("mysql  Ver 8.4.13 for macos27.2 on arm64 (Homebrew)", MySQLClientFlavor.oracle),
            ("mariadb from 11.4.14-MariaDB, client 15.2 for debian-linux-gnu (aarch64) using  EditLine wrapper", .mariaDB),
        ]
    )
    func detect(line: String, flavor: MySQLClientFlavor) async throws {
        let script = try fakeClient(printing: line)
        defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
        #expect(try await MySQLClientFlavor.detect(
            executable: script, launcher: ProcessToolLauncher(), environment: ProcessInfo.processInfo.environment
        ) == flavor)
    }

    @Test("detect returns nil for a client whose version line names neither flavour")
    func detectUnknown() async throws {
        let script = try fakeClient(printing: "mysql  Ver 14.14 Distrib 5.7.44, for osx10.19 (x86_64) using  EditLine wrapper")
        defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
        #expect(try await MySQLClientFlavor.detect(
            executable: script, launcher: ProcessToolLauncher(), environment: ProcessInfo.processInfo.environment
        ) == nil)
    }
}
