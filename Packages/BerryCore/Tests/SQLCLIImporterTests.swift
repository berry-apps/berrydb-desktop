import BerryDriverKit
import Foundation
import Testing
@testable import BerryCore

@Suite("SQLCLIImporter Tests")
struct SQLCLIImporterTests {
    @Test("Builds correct psql arguments without leaking password in arg list")
    func testPsqlArguments() {
        let file = URL(fileURLWithPath: "/tmp/dump.sql")
        let args = SQLCLIImporter.buildArguments(
            for: .psql,
            fileURL: file,
            host: "127.0.0.1",
            port: 5432,
            database: "testdb",
            user: "postgres"
        )
        
        #expect(args.contains("-h"))
        #expect(args.contains("127.0.0.1"))
        #expect(args.contains("-p"))
        #expect(args.contains("5432"))
        #expect(args.contains("-U"))
        #expect(args.contains("postgres"))
        #expect(args.contains("-w"))
        #expect(args.contains("-d"))
        #expect(args.contains("dbname='testdb'"))
        #expect(args.contains("-f"))
        #expect(args.contains("/tmp/dump.sql"))
    }

    @Test("Builds correct sqlite3 arguments")
    func testSqliteArguments() {
        let file = URL(fileURLWithPath: "/tmp/dump.sql")
        let args = SQLCLIImporter.buildArguments(
            for: .sqlite3,
            fileURL: file,
            host: nil,
            port: nil,
            database: "/tmp/target.db",
            user: nil
        )
        
        #expect(args == ["-bail", "/tmp/target.db"])
    }

    @Test("Builds correct pg_restore arguments")
    func testPgRestoreArguments() {
        let file = URL(fileURLWithPath: "/tmp/dump.pgdump")
        let args = SQLCLIImporter.buildArguments(
            for: .pg_restore,
            fileURL: file,
            host: "localhost",
            port: 5432,
            database: "testdb",
            user: "pguser"
        )

        #expect(args.contains("-w"))
        #expect(args.contains("-h"))
        #expect(args.contains("localhost"))
        #expect(args.contains("-p"))
        #expect(args.contains("5432"))
        #expect(args.contains("-U"))
        #expect(args.contains("pguser"))
        #expect(args.contains("-d"))
        #expect(args.contains("dbname='testdb'"))
        #expect(args.contains("/tmp/dump.pgdump"))
        #expect(!args.contains("-f"))
    }

    @Test("Builds correct mysql arguments")
    func testMysqlArguments() {
        let file = URL(fileURLWithPath: "/tmp/dump.sql")
        let args = SQLCLIImporter.buildArguments(
            for: .mysql,
            fileURL: file,
            host: "127.0.0.1",
            port: 3306,
            database: "mysqldb",
            user: "root"
        )

        #expect(args.contains("-h"))
        #expect(args.contains("127.0.0.1"))
        #expect(args.contains("-P"))
        #expect(args.contains("3306"))
        #expect(args.contains("-u"))
        #expect(args.contains("root"))
        #expect(args.last == "--database=mysqldb")
    }

    @Test("Finds local sqlite3 executable on system")
    func testFindExecutable() {
        let sqliteURL = SQLCLIImporter.findExecutable(.sqlite3)
        #expect(sqliteURL != nil)
        if let url = sqliteURL {
            #expect(FileManager.default.isExecutableFile(atPath: url.path))
        }
    }

    @Test("Finds pg_restore in a keg-only Homebrew libpq when nothing is linked")
    func testFindsKegOnlyLibpq() {
        let url = SQLCLIImporter.findExecutable(
            .pg_restore,
            environmentPATH: "/usr/bin:/bin",
            listDirectory: { _ in [] },
            isExecutable: { $0 == "/opt/homebrew/opt/libpq/bin/pg_restore" }
        )
        #expect(url?.path == "/opt/homebrew/opt/libpq/bin/pg_restore")
    }

    @Test("Finds pg_restore in Postgres.app")
    func testFindsPostgresApp() {
        let path = "/Applications/Postgres.app/Contents/Versions/latest/bin/pg_restore"
        let url = SQLCLIImporter.findExecutable(
            .pg_restore,
            environmentPATH: nil,
            listDirectory: { _ in [] },
            isExecutable: { $0 == path }
        )
        #expect(url?.path == path)
    }

    @Test("Prefers the highest versioned postgresql keg, compared numerically")
    func testVersionedKegsSortNumerically() {
        let dirs = SQLCLIImporter.searchDirectories(
            for: .pg_restore,
            environmentPATH: nil,
            listDirectory: { dir in
                switch dir {
                case "/opt/homebrew/opt": ["postgresql@9.6", "postgresql@17", "postgresql@16", "libpq", "openssl@3"]
                case "/opt/local/lib": ["postgresql13", "postgresql9", "mysql8"]
                default: []
                }
            }
        )
        let kegs = dirs.filter { $0.hasPrefix("/opt/homebrew/opt/postgresql@") }
        #expect(kegs == [
            "/opt/homebrew/opt/postgresql@17/bin",
            "/opt/homebrew/opt/postgresql@16/bin",
            "/opt/homebrew/opt/postgresql@9.6/bin",
        ])
        let ports = dirs.filter { $0.hasPrefix("/opt/local/lib/") }
        #expect(ports == ["/opt/local/lib/postgresql13/bin", "/opt/local/lib/postgresql9/bin"])
        #expect(!dirs.contains("/opt/homebrew/opt/openssl@3/bin"))
    }

    @Test("Linked locations are searched before kegs and app bundles")
    func testLinkedDirectoriesComeFirst() {
        let dirs = SQLCLIImporter.searchDirectories(
            for: .pg_restore,
            environmentPATH: nil,
            listDirectory: { _ in [] }
        )
        #expect(Array(dirs.prefix(4)) == ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"])
        let libpq = dirs.firstIndex(of: "/opt/homebrew/opt/libpq/bin")
        let app = dirs.firstIndex(of: "/Applications/Postgres.app/Contents/Versions/latest/bin")
        #expect(libpq != nil && app != nil)
    }

    @Test("Falls back to the process PATH, without duplicates")
    func testFallsBackToProcessPATH() {
        let dirs = SQLCLIImporter.searchDirectories(
            for: .pg_restore,
            environmentPATH: "/custom/pg/bin:/usr/bin::/custom/pg/bin",
            listDirectory: { _ in [] }
        )
        #expect(dirs.last == "/custom/pg/bin")
        #expect(dirs.filter { $0 == "/usr/bin" }.count == 1)
        #expect(dirs.filter { $0 == "/custom/pg/bin" }.count == 1)
        #expect(!dirs.contains(""))
    }

    @Test("Finds mysql in a keg-only Homebrew mysql-client")
    func testFindsKegOnlyMySQLClient() {
        let url = SQLCLIImporter.findExecutable(
            .mysql,
            environmentPATH: nil,
            listDirectory: { _ in [] },
            isExecutable: { $0 == "/opt/homebrew/opt/mysql-client/bin/mysql" }
        )
        #expect(url?.path == "/opt/homebrew/opt/mysql-client/bin/mysql")
    }

    @Test("PostgreSQL locations are not searched for sqlite3")
    func testSqliteSearchStaysNarrow() {
        let dirs = SQLCLIImporter.searchDirectories(
            for: .sqlite3,
            environmentPATH: nil,
            listDirectory: { _ in ["postgresql@17"] }
        )
        #expect(!dirs.contains { $0.contains("postgres") || $0.contains("libpq") })
    }

    @Test("Relative PATH entries are ignored")
    func testRelativePATHEntriesIgnored() {
        let dirs = SQLCLIImporter.searchDirectories(
            for: .pg_restore,
            environmentPATH: ".:bin:./tools:/abs/bin",
            listDirectory: { _ in [] }
        )
        #expect(dirs.allSatisfy { $0.hasPrefix("/") })
        #expect(dirs.last == "/abs/bin")
    }

    @Test("A bundled pg_restore wins over a Homebrew one")
    func bundledPgRestoreWinsOverHomebrew() {
        let bundled = "/Apps/BerryDB.app/Contents/Helpers"
        let url = SQLCLIImporter.findExecutable(
            .pg_restore,
            environmentPATH: nil,
            bundledHelpers: bundled,
            sandboxed: false,
            listDirectory: { _ in [] },
            isExecutable: { $0 == "\(bundled)/pg_restore" || $0 == "/opt/homebrew/opt/libpq/bin/pg_restore" }
        )
        #expect(url?.path == "\(bundled)/pg_restore")
    }

    @Test("A sandboxed search probes only the bundled helpers and /usr/bin")
    func sandboxedSearchSkipsHomebrew() {
        let bundled = "/Apps/BerryDB.app/Contents/Helpers"
        let dirs = SQLCLIImporter.searchDirectories(
            for: .psql,
            environmentPATH: "/opt/homebrew/bin:/abs/bin",
            bundledHelpers: bundled,
            sandboxed: true,
            listDirectory: { _ in ["postgresql@17"] }
        )
        #expect(dirs == [bundled, "/usr/bin"])

        let url = SQLCLIImporter.findExecutable(
            .psql,
            environmentPATH: "/opt/homebrew/bin",
            bundledHelpers: bundled,
            sandboxed: true,
            listDirectory: { _ in [] },
            isExecutable: { $0 == "/opt/homebrew/bin/psql" }
        )
        #expect(url == nil)
    }

    @Test("The bundled helpers are not searched for mysql")
    func mysqlIsNotLookedForInHelpers() {
        let bundled = "/Apps/BerryDB.app/Contents/Helpers"
        let dirs = SQLCLIImporter.searchDirectories(
            for: .mysql,
            environmentPATH: nil,
            bundledHelpers: bundled,
            sandboxed: false,
            listDirectory: { _ in [] }
        )
        #expect(!dirs.contains(bundled))

        let sandboxedDirs = SQLCLIImporter.searchDirectories(
            for: .mysql,
            environmentPATH: nil,
            bundledHelpers: bundled,
            sandboxed: true,
            listDirectory: { _ in [] }
        )
        #expect(sandboxedDirs == ["/usr/bin"])
    }

    // MARK: - Password delivery

    /// A password with the characters the two file formats treat
    /// specially: the colon and backslash of a PostgreSQL password file,
    /// the hash sign and quotes of an option file.
    private static let password = #"s3:cr\et#"'"#
    private static let file = URL(fileURLWithPath: "/tmp/dump.sql")

    private static func profile(
        for executable: CLIExecutable, host: String? = "db.internal.example", port: Int? = nil,
        username: String? = "app", password: String? = SQLCLIImporterTests.password,
        tlsMode: TLSMode = .disable
    ) -> ConnectionConfig {
        ConnectionConfig(
            driver: executable == .mysql ? .mysql : .postgres, name: "profile",
            host: host, port: port ?? (executable == .mysql ? 3306 : 5433),
            username: username, password: password, database: "appdb", tlsMode: tlsMode
        )
    }

    private struct UnexpectedExport: Error {}

    private static func invocation(
        for executable: CLIExecutable, config: ConnectionConfig, mysqlClient: MySQLClientFlavor? = .oracle,
        tunnelLocalPort: Int? = nil, inheritedEnvironment: [String: String] = [:],
        passwordFile: (ClientPasswordFile) throws -> URL
    ) throws -> CLIInvocation {
        try SQLCLIImporter.invocation(
            for: executable, fileURL: file, config: config,
            mysqlClient: executable == .mysql ? mysqlClient : nil,
            tunnelLocalPort: tunnelLocalPort, inheritedEnvironment: inheritedEnvironment,
            systemTrustRoots: { throw UnexpectedExport() }, passwordFile: passwordFile
        )
    }

    @Test(
        "No client tool gets a password in its environment or arguments, the profile's or an inherited one",
        arguments: [CLIExecutable.psql, .pg_restore, .mysql]
    )
    func passwordNeverInEnvironment(executable: CLIExecutable) throws {
        let inherited = [
            "PGPASSWORD": "inherited-pg", "MYSQL_PWD": "inherited-my", "PGPASSFILE": "/elsewhere/.pgpass",
            "PATH": "/usr/bin",
        ]
        let passwords = PasswordFileRecorder()
        let invocation = try Self.invocation(
            for: executable, config: Self.profile(for: executable), inheritedEnvironment: inherited,
            passwordFile: passwords.write
        )
        #expect(invocation.environment["PGPASSWORD"] == nil)
        #expect(invocation.environment["MYSQL_PWD"] == nil)
        #expect(invocation.environment["PATH"] == "/usr/bin")
        for text in Array(invocation.environment.values) + invocation.arguments {
            #expect(!text.contains(Self.password), "\(executable.binaryName)")
            #expect(!text.contains("inherited-"), "\(executable.binaryName)")
        }
        // The password went to the writer of the file, once, and the tool
        // is told only where the file is.
        #expect(passwords.files.count == 1)
        #expect(invocation.temporaryFiles == [passwords.url])
        if executable != .mysql {
            #expect(invocation.environment["PGPASSFILE"] == passwords.url.path)
        }
    }

    /// Records the commands it is asked to run and starts none.
    private final class CommandRecorder: ExternalToolLauncher, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [ExternalToolCommand] = []
        var commands: [ExternalToolCommand] { lock.withLock { recorded } }

        func run(_ command: ExternalToolCommand) async throws -> ExternalToolOutput {
            lock.withLock { recorded.append(command) }
            return ExternalToolOutput(terminationStatus: 0, standardOutput: Data("mysql  Ver 8.4.13 for macos15 on arm64".utf8))
        }
    }

    @Test("The runs that reach no server, the version probe and the archive listing, get no inherited password either")
    func passwordNeverInEnvironmentOfProbes() async throws {
        let inherited = [
            "PGPASSWORD": "inherited-pg", "MYSQL_PWD": "inherited-my", "MYSQL_HOST": "other.example",
            "PATH": "/usr/bin",
        ]
        let launcher = CommandRecorder()
        let flavor = try await MySQLClientFlavor.detect(
            executable: URL(fileURLWithPath: "/opt/homebrew/bin/mysql"), launcher: launcher, environment: inherited
        )
        #expect(flavor == .oracle)
        let probe = try #require(launcher.commands.first)
        #expect(probe.arguments == ["--no-defaults", "--version"])
        #expect(probe.environment == ["PATH": "/usr/bin"])

        let listing = PGRestoreListing.command(
            executableURL: URL(fileURLWithPath: "/opt/homebrew/bin/pg_restore"), fileURL: Self.file,
            inheritedEnvironment: inherited
        )
        #expect(listing.environment == ["MYSQL_HOST": "other.example", "PATH": "/usr/bin", "LC_ALL": "C"])

        // Whatever builds a command, the variables are not kept.
        let command = ExternalToolCommand(
            executableURL: URL(fileURLWithPath: "/usr/bin/sqlite3"), arguments: [], environment: inherited,
            standardInput: nil, capturesStandardOutput: false
        )
        #expect(command.environment == ["MYSQL_HOST": "other.example", "PATH": "/usr/bin"])
    }

    @Test(
        "mysql reads the password from an option file named by its first argument, and no other option file",
        arguments: [MySQLClientFlavor.oracle, .mariaDB, nil]
    )
    func mysqlDefaultsFileIsFirstArgument(flavor: MySQLClientFlavor?) throws {
        let passwords = PasswordFileRecorder()
        let invocation = try Self.invocation(
            for: .mysql, config: Self.profile(for: .mysql), mysqlClient: flavor,
            inheritedEnvironment: ["MYSQL_TEST_LOGIN_FILE": "/elsewhere/.mylogin.cnf"],
            passwordFile: passwords.write
        )
        #expect(invocation.arguments.first == "--defaults-file=\(passwords.url.path)")
        #expect(invocation.arguments.dropFirst().first == "--protocol=TCP")
        #expect(!invocation.arguments.contains("--no-defaults"))
        #expect(!invocation.arguments.contains { $0.hasPrefix("--defaults-extra-file") })
        #expect(invocation.arguments.filter { $0.hasPrefix("--defaults-file") }.count == 1)
        #expect(invocation.environment["MYSQL_TEST_LOGIN_FILE"] == "/dev/null")
        #expect(invocation.temporaryFiles == [passwords.url])
        #expect(passwords.texts == ["[client]\npassword=\"s3:cr\\\\et#\\\"'\"\n"])

        // Without a password there is nothing to read: no file is written
        // and no option file is read at all.
        let none = PasswordFileRecorder()
        let open = try Self.invocation(
            for: .mysql, config: Self.profile(for: .mysql, password: nil), mysqlClient: flavor,
            passwordFile: none.write
        )
        #expect(open.arguments.first == "--no-defaults")
        #expect(!open.arguments.contains { $0.hasPrefix("--defaults-file") })
        #expect(none.files.isEmpty)
        #expect(open.temporaryFiles.isEmpty)
    }

    @Test(
        "The PostgreSQL password file escapes a colon and a backslash in every field",
        arguments: [CLIExecutable.psql, .pg_restore]
    )
    func passFileEscapesColonAndBackslash(executable: CLIExecutable) throws {
        let passwords = PasswordFileRecorder()
        let invocation = try Self.invocation(
            for: executable, config: Self.profile(for: executable), passwordFile: passwords.write
        )
        #expect(invocation.environment["PGPASSFILE"] == passwords.url.path)
        #expect(invocation.environment["PGPASSWORD"] == nil)
        #expect(passwords.texts == ["db.internal.example:5433:*:app:s3\\:cr\\\\et#\"'\n"])

        // An IPv6 address and a user name with both characters.
        let odd = PasswordFileRecorder()
        _ = try Self.invocation(
            for: executable,
            config: Self.profile(for: executable, host: "fe80::1", username: #"dom\app:1"#, password: #"\:"#),
            passwordFile: odd.write
        )
        #expect(odd.texts == [#"fe80\:\:1:5433:*:dom\\app\:1:\\\:"# + "\n"])
    }

    @Test(
        "The PostgreSQL password file is keyed by what libpq looks up: the -h, -p and -U values",
        arguments: [CLIExecutable.psql, .pg_restore]
    )
    func passFileKey(executable: CLIExecutable) throws {
        // Through a tunnel libpq dials 127.0.0.1 at the tunnel's port and
        // still looks the line up by the profile's host.
        let tunneled = PasswordFileRecorder()
        let invocation = try Self.invocation(
            for: executable, config: Self.profile(for: executable, password: "pw"), tunnelLocalPort: 61_250,
            passwordFile: tunneled.write
        )
        #expect(invocation.environment["PGHOSTADDR"] == "127.0.0.1")
        #expect(tunneled.texts == ["db.internal.example:61250:*:app:pw\n"])

        // The user the driver signs in as when the profile names none.
        let defaultUser = PasswordFileRecorder()
        _ = try Self.invocation(
            for: executable, config: Self.profile(for: executable, username: nil, password: "pw"),
            passwordFile: defaultUser.write
        )
        #expect(defaultUser.texts == ["db.internal.example:5433:*:postgres:pw\n"])

        // An option that is not passed is left to libpq's default, which
        // the wildcard matches.
        let bare = PasswordFileRecorder()
        let config = ConnectionConfig(
            driver: .postgres, name: "profile", host: "", port: nil, username: "", password: "pw",
            database: "appdb", tlsMode: .disable
        )
        let unnamed = try Self.invocation(for: executable, config: config, passwordFile: bare.write)
        #expect(!unnamed.arguments.contains("-h") && !unnamed.arguments.contains("-p") && !unnamed.arguments.contains("-U"))
        #expect(bare.texts == ["*:*:*:*:pw\n"])
    }

    /// A directory the test owns, standing in for the temporary directory.
    private static func scratchDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SQLCLIImporterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private static func permissions(_ url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    @Test(
        "The password file is private to the user while the tool runs and gone afterwards",
        arguments: [CLIExecutable.psql, .pg_restore, .mysql]
    )
    func temporaryPasswordFilesAreRemoved(executable: CLIExecutable) throws {
        let scratch = try Self.scratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let directory = scratch.appendingPathComponent("auth", isDirectory: true)
        // What a run that was killed left behind: nothing holds its lock.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let leftovers = [
            directory.appendingPathComponent("pgpass-\(UUID().uuidString)"),
            directory.appendingPathComponent("client-\(UUID().uuidString).cnf"),
        ]
        for leftover in leftovers {
            #expect(FileManager.default.createFile(atPath: leftover.path, contents: Data("left behind\n".utf8)))
        }

        let invocation = try Self.invocation(
            for: executable, config: Self.profile(for: executable),
            passwordFile: { try $0.write(in: directory) }
        )
        let file = try #require(invocation.temporaryFiles.first)
        #expect(invocation.temporaryFiles.count == 1)
        #expect(file.deletingLastPathComponent().path == directory.path)
        #expect(try Self.permissions(file) == 0o600)
        #expect(try Self.permissions(directory) == 0o700)
        let text = try String(contentsOf: file, encoding: .utf8)
        if executable == .mysql {
            #expect(invocation.arguments.first == "--defaults-file=\(file.path)")
            #expect(text == "[client]\npassword=\"s3:cr\\\\et#\\\"'\"\n")
        } else {
            #expect(invocation.environment["PGPASSFILE"] == file.path)
            #expect(text == "db.internal.example:5433:*:app:s3\\:cr\\\\et#\"'\n")
        }
        for leftover in leftovers {
            #expect(!FileManager.default.fileExists(atPath: leftover.path), "\(leftover.lastPathComponent)")
        }

        invocation.removeTemporaryFiles()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test(
        "A run that stops before it is built leaves no file behind",
        arguments: [CLIExecutable.psql, .pg_restore, .mysql]
    )
    func refusedRunLeavesNoFile(executable: CLIExecutable) throws {
        let scratch = try Self.scratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let directory = scratch.appendingPathComponent("auth", isDirectory: true)
        let verifying = Self.profile(for: executable, tlsMode: .verifyFull)

        // The export of the keychain's roots fails: the password is not
        // written, since its file comes last.
        let unwritten = PasswordFileRecorder()
        #expect(throws: KeychainTrustRoots.ExportError.self) {
            try SQLCLIImporter.invocation(
                for: executable, fileURL: Self.file, config: verifying, mysqlClient: executable == .mysql ? .oracle : nil,
                tunnelLocalPort: nil, inheritedEnvironment: [:],
                systemTrustRoots: { throw KeychainTrustRoots.ExportError.noTrustedRoots },
                passwordFile: unwritten.write
            )
        }
        #expect(unwritten.files.isEmpty)

        // The password file cannot be written: the roots already exported
        // are removed again.
        let roots = scratch.appendingPathComponent("roots.pem")
        struct Unwritable: Error {}
        #expect(throws: Unwritable.self) {
            try SQLCLIImporter.invocation(
                for: executable, fileURL: Self.file, config: verifying, mysqlClient: executable == .mysql ? .oracle : nil,
                tunnelLocalPort: nil, inheritedEnvironment: [:],
                systemTrustRoots: {
                    try Data("roots\n".utf8).write(to: roots)
                    return roots
                },
                passwordFile: { _ in throw Unwritable() }
            )
        }
        #expect(!FileManager.default.fileExists(atPath: roots.path))

        // A password the file cannot hold: nothing is exported or written.
        let unsupported = Self.profile(for: executable, password: "two\u{0}parts", tlsMode: .verifyFull)
        #expect(throws: ClientPasswordFileError.unsupportedCharacter(executable)) {
            try SQLCLIImporter.invocation(
                for: executable, fileURL: Self.file, config: unsupported, mysqlClient: executable == .mysql ? .oracle : nil,
                tunnelLocalPort: nil, inheritedEnvironment: [:],
                systemTrustRoots: {
                    try Data("roots\n".utf8).write(to: roots)
                    return roots
                },
                passwordFile: { try $0.write(in: directory) }
            )
        }
        #expect(!FileManager.default.fileExists(atPath: roots.path))
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }
}
