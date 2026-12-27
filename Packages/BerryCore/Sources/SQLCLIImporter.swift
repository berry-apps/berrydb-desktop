import BerryDriverKit
import BerryTunnel
import Foundation

public enum CLIExecutable: Sendable {
    case psql
    case mysql
    case sqlite3
    case pg_restore

    public var binaryName: String {
        switch self {
        case .psql: "psql"
        case .mysql: "mysql"
        case .sqlite3: "sqlite3"
        case .pg_restore: "pg_restore"
        }
    }
}

/// Which client a `mysql` binary is. The app does not ship one, and
/// Homebrew's mariadb formula links its client as `mysql` too, so either can
/// be found. They take different TLS options: Oracle's has --ssl-mode,
/// MariaDB's has --ssl and --ssl-verify-server-cert.
/// https://dev.mysql.com/doc/refman/8.4/en/connection-options.html
/// https://mariadb.com/docs/server/clients-and-utilities/mariadb-client/mariadb-command-line-client
public enum MySQLClientFlavor: Sendable, Equatable {
    case oracle
    case mariaDB

    /// Reads the line `mysql --version` prints. MariaDB clients name
    /// themselves, as in "mysql  Ver 15.1 Distrib 10.11.20-MariaDB" and
    /// "mariadb from 11.4.14-MariaDB, client 15.2". Oracle's 8.0 and later
    /// print "Ver 8.4.13 for ..."; 5.7 printed "Ver 14.14 Distrib 5.7.44"
    /// and is not recognised, since its options were not checked here.
    public init?(versionOutput: String) {
        if versionOutput.contains("-MariaDB") {
            self = .mariaDB
            return
        }
        guard let match = versionOutput.firstMatch(of: /\bVer (\d+)\.\d+\.\d+/),
              let major = Int(match.1), major >= 8 else { return nil }
        self = .oracle
    }

    /// Runs `executable --version` through `launcher` and reads its
    /// output; nil when the output names neither client. The run is given no
    /// host, user or password, so it reaches no server, and none of the
    /// client variables `environment` holds, an inherited password among
    /// them.
    static func detect(
        executable: URL, launcher: any ExternalToolLauncher, environment: [String: String]
    ) async throws -> MySQLClientFlavor? {
        let output = try await launcher.run(ExternalToolCommand(
            executableURL: executable,
            arguments: ["--no-defaults", "--version"],
            environment: SQLCLIImporter.withoutMySQLClientVariables(environment),
            standardInput: nil,
            capturesStandardOutput: true
        ))
        return MySQLClientFlavor(versionOutput: String(decoding: output.standardOutput, as: UTF8.self))
    }
}

/// Why a profile's TLS settings cannot be handed to the mysql client found.
public enum MySQLClientTLSError: Error, Equatable, LocalizedError {
    /// `mysql --version` named neither Oracle's MySQL 8.0 or later nor
    /// MariaDB's client, and the profile's mode requires TLS.
    case unrecognizedClient
    /// MariaDB's client cannot require TLS without verifying the server's
    /// certificate.
    case requireUnsupportedByMariaDB
    /// MariaDB's client skips the host name check when it dials 127.0.0.1
    /// or ::1, as it does through an SSH tunnel.
    case hostCheckSkippedByMariaDB

    public var errorDescription: String? {
        switch self {
        case .unrecognizedClient:
            "The mysql client found is not one whose TLS options are known (MySQL 8.0 or later, or MariaDB), so it cannot be made to enforce the connection's TLS mode, which requires TLS. Make a MySQL 8.0 or later client the first mysql found, or \(Self.withoutCLI)."
        case .requireUnsupportedByMariaDB:
            "The mysql client found is MariaDB's, which cannot enforce the connection's require TLS mode: it either falls back to an unencrypted connection or also verifies the server's certificate. \(Self.useOracleClient)"
        case .hostCheckSkippedByMariaDB:
            "The mysql client found is MariaDB's, which does not check the server's host name when it connects to 127.0.0.1 or ::1, as it does through an SSH tunnel, so it cannot enforce the connection's verify-full TLS mode. \(Self.useOracleClient)"
        }
    }

    private static let useOracleClient = "Make the MySQL client the first mysql found (Homebrew's mysql-client formula is not linked, so a linked MariaDB is found first until `brew unlink mariadb`), or \(withoutCLI)."

    /// The Import SQL sheet's toggle for the command-line client. Its label
    /// has no translation yet, so this is the text every user sees.
    private static let withoutCLI = "turn off \"Use High-Performance CLI Engine (if installed)\" to import without the command-line client"
}

/// How a client tool runs an imported script, matching the in-process
/// import: stop at the first failed statement, and run every statement in
/// one transaction that is rolled back when any of them fails.
public struct CLIScriptOptions: Sendable, Equatable {
    public var stopOnError: Bool
    public var singleTransaction: Bool

    public init(stopOnError: Bool = true, singleTransaction: Bool = false) {
        self.stopOnError = stopOnError
        self.singleTransaction = singleTransaction
    }
}

extension CLIScriptOptions {
    /// Whether psql is told to stop at the first failure: always inside a
    /// single transaction, where Postgres rejects every statement after a
    /// failed one anyway.
    public var psqlStopsOnError: Bool { stopOnError || singleTransaction }
}

/// Why a client tool cannot run a script the way the import options ask.
public enum CLIScriptOptionError: Error, Equatable, LocalizedError {
    /// mysql and sqlite3 have no option that wraps a script in a single
    /// transaction.
    case singleTransactionUnsupported(CLIExecutable)

    public var errorDescription: String? {
        switch self {
        case .singleTransactionUnsupported(let executable):
            "\(executable.binaryName) cannot run the import inside a single transaction. Turn off \"Wrap in single transaction\", or turn off \"Import with \(executable.binaryName)\" to import without the command-line client."
        }
    }
}

/// Arguments and environment for one run of a client tool.
public struct CLIInvocation: Sendable, Equatable {
    public let arguments: [String]
    public let environment: [String: String]
    /// Files written for this run: the exported root certificates and the
    /// file the tool reads the connection's password from. The tool reads
    /// them for as long as it runs, so they are removed only after it
    /// exits.
    public let temporaryFiles: [URL]
    /// The port the tool dials on a connection through an SSH tunnel. It is
    /// for this run only and passes nothing on before the tool has started.
    var tunnelPort: SSHToolPort?

    public func removeTemporaryFiles() {
        for file in temporaryFiles {
            ToolRunFile.remove(file)
        }
    }
}

public enum SQLCLIImporter {
    /// Locations where a package manager links client binaries. Searched
    /// first, so a tool the user deliberately linked wins over a keg.
    private static let linkedDirectories = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/usr/bin",
        "/bin",
        "/opt/local/bin",
    ]

    /// Homebrew prefixes for Apple silicon and Intel.
    private static let homebrewOptDirectories = ["/opt/homebrew/opt", "/usr/local/opt"]

    /// Environment variable that marks a sandboxed process: a sandboxed
    /// ad-hoc-signed build of this app on macOS 27.2.1 had it set to its
    /// bundle identifier. Once it is set the Homebrew and PATH probes are
    /// left out: App Sandbox opens only limited parts of the file system to
    /// an app, and not even the entitlements for files the user selects let
    /// it run programs outside its app bundle, sandbox container or app
    /// group containers
    /// (https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox).
    static let sandboxContainerKey = "APP_SANDBOX_CONTAINER_ID"

    public static func findExecutable(_ executable: CLIExecutable) -> URL? {
        let fileManager = FileManager.default
        let environment = ProcessInfo.processInfo.environment
        return findExecutable(
            executable,
            environmentPATH: environment["PATH"],
            bundledHelpers: Bundle.main.bundleURL
                .appendingPathComponent("Contents/Helpers", isDirectory: true).path,
            sandboxed: environment[sandboxContainerKey] != nil,
            listDirectory: { (try? fileManager.contentsOfDirectory(atPath: $0)) ?? [] },
            isExecutable: { fileManager.isExecutableFile(atPath: $0) }
        )
    }

    /// Whether the tool at `url` is the app's own copy and not one the person
    /// installed.
    static func isBundled(_ url: URL) -> Bool {
        url.path(percentEncoded: false).hasPrefix(Bundle.main.bundleURL.path + "/")
    }

    static func findExecutable(
        _ executable: CLIExecutable,
        environmentPATH: String?,
        bundledHelpers: String? = nil,
        sandboxed: Bool = false,
        listDirectory: (String) -> [String],
        isExecutable: (String) -> Bool
    ) -> URL? {
        let dirs = searchDirectories(
            for: executable,
            environmentPATH: environmentPATH,
            bundledHelpers: bundledHelpers,
            sandboxed: sandboxed,
            listDirectory: listDirectory
        )
        for dir in dirs {
            let path = "\(dir)/\(executable.binaryName)"
            if isExecutable(path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    /// Every directory to probe for `executable`, in priority order.
    ///
    /// `bundledHelpers` is the app's `Contents/Helpers` directory.
    /// `sandboxed` restricts the search to it and `/usr/bin`.
    ///
    /// Homebrew's `libpq`, `postgresql@N`, `mysql-client` and `mysql@N`
    /// formulae are keg-only (`brew info --json=v2` reports
    /// `keg_only: true`), so their binaries are never linked into
    /// `/opt/homebrew/bin`. An app launched from Finder also does not
    /// inherit the PATH a shell profile sets, so the process PATH is only
    /// a last resort. Versioned installs are probed newest first: pg_restore
    /// cannot read an archive format newer than its own (pg_restore 16.16
    /// rejects a pg_dump 19.0 archive with "unsupported version (1.16) in
    /// file header").
    static func searchDirectories(
        for executable: CLIExecutable,
        environmentPATH: String?,
        bundledHelpers: String? = nil,
        sandboxed: Bool = false,
        listDirectory: (String) -> [String]
    ) -> [String] {
        // Only psql and pg_restore are shipped in Contents/Helpers; the
        // bundled copy is probed first so the version the app was tested
        // with is the one that runs.
        var bundled: [String] = []
        if let bundledHelpers, executable == .psql || executable == .pg_restore {
            bundled = [bundledHelpers]
        }

        // A sandboxed process can run only what is inside the bundle and the
        // system's own binaries.
        if sandboxed {
            return bundled + ["/usr/bin"]
        }

        var dirs = bundled + linkedDirectories

        switch executable {
        case .psql, .pg_restore:
            for opt in homebrewOptDirectories {
                dirs.append("\(opt)/libpq/bin")
                dirs += versioned(listDirectory(opt), prefix: "postgresql@").map { "\(opt)/\($0)/bin" }
            }
            dirs.append("/Applications/Postgres.app/Contents/Versions/latest/bin")
            dirs += versioned(listDirectory("/opt/local/lib"), prefix: "postgresql").map { "/opt/local/lib/\($0)/bin" }

        case .mysql:
            for opt in homebrewOptDirectories {
                dirs.append("\(opt)/mysql-client/bin")
                let entries = listDirectory(opt)
                dirs += versioned(entries, prefix: "mysql-client@").map { "\(opt)/\($0)/bin" }
                dirs += versioned(entries, prefix: "mysql@").map { "\(opt)/\($0)/bin" }
            }
            dirs.append("/usr/local/mysql/bin")

        case .sqlite3:
            break
        }

        // A relative entry would resolve against the app's working
        // directory, and the tool found here is handed the connection
        // password, so only absolute PATH entries are trusted.
        for dir in (environmentPATH ?? "").split(separator: ":").map(String.init) where dir.hasPrefix("/") {
            dirs.append(dir)
        }

        var seen = Set<String>()
        return dirs.filter { seen.insert($0).inserted }
    }

    /// Entries named `prefix` followed by a dotted version number, highest
    /// version first. Compared numerically so `postgresql@17` sorts above
    /// `postgresql@9.6`.
    private static func versioned(_ entries: [String], prefix: String) -> [String] {
        let parsed: [(name: String, version: [Int])] = entries.compactMap { name in
            guard name.hasPrefix(prefix) else { return nil }
            let parts = name.dropFirst(prefix.count).split(separator: ".", omittingEmptySubsequences: false)
            let version = parts.compactMap { Int($0) }
            guard !parts.isEmpty, version.count == parts.count else { return nil }
            return (name, version)
        }
        return parsed
            .sorted { $1.version.lexicographicallyPrecedes($0.version) }
            .map(\.name)
    }

    public static func buildArguments(
        for executable: CLIExecutable,
        fileURL: URL,
        host: String?,
        port: Int?,
        database: String?,
        user: String?,
        clean: Bool = false,
        skipOwnershipAndPrivileges: Bool = false,
        scriptOptions: CLIScriptOptions = CLIScriptOptions()
    ) -> [String] {
        var args: [String] = []
        switch executable {
        case .psql:
            // -X skips ~/.psqlrc, which runs after the -v options and can
            // undo them: with "\set ON_ERROR_STOP 0" in it, psql 16.16 given
            // -v ON_ERROR_STOP=1 ran past a failed statement and exited 0.
            args.append(contentsOf: ["-w", "-X"])
            // psql exits 0 after failed statements unless ON_ERROR_STOP is
            // set, and then exits 3 (EXIT STATUS in psql(1)). Under
            // --single-transaction psql sends ROLLBACK instead of COMMIT
            // only when ON_ERROR_STOP is set, so a wrapped import always
            // sets it: after one failure Postgres rejects every later
            // statement of the transaction, so continuing changes nothing.
            // https://www.postgresql.org/docs/current/app-psql.html
            if scriptOptions.psqlStopsOnError {
                args.append(contentsOf: ["-v", "ON_ERROR_STOP=1"])
            }
            if scriptOptions.singleTransaction {
                args.append("--single-transaction")
            }
            if let host, !host.isEmpty { args.append(contentsOf: ["-h", host]) }
            if let port, port > 0 { args.append(contentsOf: ["-p", "\(port)"]) }
            if let user, !user.isEmpty { args.append(contentsOf: ["-U", user]) }
            if let database, !database.isEmpty { args.append(contentsOf: ["-d", libpqDatabaseConninfo(database)]) }
            // psql also runs commands of its own in a script, anywhere in a
            // line, and some of them start programs or open files. After
            // \restrict it refuses all of them until \unrestrict gives the
            // same key, which is a new one for each run
            // (https://www.postgresql.org/docs/current/app-psql.html). The
            // mode came with 18 and with 17.6, 16.10, 15.14, 14.19 and 13.22
            // (https://www.postgresql.org/docs/release/17.6/). An older psql
            // stops at the first -c, before it reads the script: verified
            // with psql 12.22. So ON_ERROR_STOP is on until then for a run
            // past failures as well. The script comes from standard input,
            // see `ClientScript`.
            let key = UUID().uuidString.replacing("-", with: "")
            let restrict = ["-c", restrictCommand + key], unrestrict = ["-c", "\\unrestrict " + key]
            if !scriptOptions.psqlStopsOnError {
                args += ["-v", "ON_ERROR_STOP=on"] + restrict + unrestrict
                args += ["-c", "\\set ON_ERROR_STOP 0"]
            }
            args += restrict + ["-f", "-"]
            if !scriptOptions.psqlStopsOnError {
                args += unrestrict
                // Running past failures, psql exits 0 whatever happened, so
                // it prints LAST_ERROR_SQLSTATE once the script is done:
                // 00000 when no statement failed. Query results go to
                // /dev/null so standard output carries only \echo lines.
                // With psql 16.16, a script whose second statement failed
                // printed 42P01 and one without failures printed 00000.
                args.append(contentsOf: ["-o", "/dev/null", "-c", "\\echo \(psqlLastErrorMarker):LAST_ERROR_SQLSTATE"])
            }

        case .pg_restore:
            args.append("-w")
            if clean {
                // Without --if-exists, --clean issues a plain DROP for every
                // archived object, and each one missing from the target
                // (an empty database, a partial earlier restore) is an
                // error. Verified with pg_restore 19.0 against PostgreSQL 16.
                args.append(contentsOf: ["--clean", "--if-exists"])
            }
            if skipOwnershipAndPrivileges {
                // Roles belong to the server, not to the dumped database, so
                // an archive names its owners and grantees without creating
                // them. Every ALTER ... OWNER TO and GRANT for a role the
                // target lacks fails. With --no-owner the connecting user
                // owns the restored objects; --no-privileges skips the
                // GRANT and REVOKE commands, default privileges included.
                // Verified with pg_restore 19.0 against PostgreSQL 16: for
                // an archive naming two missing roles, the eight ownership
                // and grant statements that failed without these options
                // were not sent with them, and both runs left the same rows
                // and owners.
                args.append(contentsOf: ["--no-owner", "--no-privileges"])
            }
            if let host, !host.isEmpty { args.append(contentsOf: ["-h", host]) }
            if let port, port > 0 { args.append(contentsOf: ["-p", "\(port)"]) }
            if let user, !user.isEmpty { args.append(contentsOf: ["-U", user]) }
            if let database, !database.isEmpty { args.append(contentsOf: ["-d", libpqDatabaseConninfo(database)]) }
            args.append(fileURL.path(percentEncoded: false))

        case .mysql:
            // Reading a script from standard input, mysql stops at the first
            // failed statement and exits 1; --force runs on and exits 0.
            // Verified with the clients of the mysql 8.4 and mariadb 11.8
            // images. scriptFailure reads the errors it printed instead.
            if !scriptOptions.stopOnError { args.append("--force") }
            // The port of an SSH tunnel stays open over a drop. By default
            // the client connects again once each time the connection is
            // lost, and the rest of the script would run without the
            // settings and temporary tables it had set up
            // (https://dev.mysql.com/doc/refman/8.4/en/mysql-command-options.html#option_mysql_reconnect).
            args.append("--skip-reconnect")
            // Without it the client runs commands of its own in the script,
            // such as system and source. With it, input that is not typed
            // has only delimiter and charset
            // (https://dev.mysql.com/doc/refman/8.4/en/mysql-command-options.html#option_mysql_binary-mode,
            // https://mariadb.com/kb/en/mariadb-command-line-client/).
            // Verified with the clients of mysql 8.4.13 and mariadb 11.8.10,
            // which still read the first line of a mariadb-dump file and
            // DELIMITER lines that end with CRLF.
            args.append("--binary-mode")
            if let host, !host.isEmpty { args.append(contentsOf: ["-h", host]) }
            if let port, port > 0 { args.append(contentsOf: ["-P", "\(port)"]) }
            if let user, !user.isEmpty { args.append(contentsOf: ["-u", user]) }
            // Attached to its option, so a name starting with "--" cannot be
            // read as another option: as a positional argument, a database
            // named --ssl-mode=DISABLED turned TLS off in mysql 8.4.13 after
            // --ssl-mode=VERIFY_CA, and --skip-ssl did so in the mariadb
            // 11.8 client; as --database= both still verified.
            if let database, !database.isEmpty { args.append("--database=\(database)") }

        case .sqlite3:
            // sqlite3 runs past a failed statement unless -bail is given,
            // and exits 1 in both cases: verified with sqlite3 3.54.0.
            // https://sqlite.org/cli.html
            if scriptOptions.stopOnError { args.append("-bail") }
            // sqlite3 then refuses its commands and functions that start
            // programs or open other files, ATTACH included, and stops there
            // (https://www.sqlite.org/cli.html). The option came with 3.37.0
            // (https://www.sqlite.org/releaselog/3_37_0.html), and an older
            // sqlite3 stops at it before it reads the script.
            args.append("-safe")
            // The database is the one argument given by position, and
            // sqlite3 reads an argument that starts with "-" as an option:
            // sqlite3 3.54.0 given -x.db stopped with "unknown option:
            // -x.db", and given ./-x.db opened that file. So such a name is
            // given as a path in the current directory, which is the same
            // file.
            if let database, !database.isEmpty { args.append(database.hasPrefix("-") ? "./" + database : database) }
        }
        return args
    }

    private static let restrictCommand = "\\restrict "

    /// The key that `arguments` start the restricted mode of psql with.
    static func scriptKey(in arguments: [String]) -> String? {
        arguments.last { $0.hasPrefix(restrictCommand) }.map { String($0.dropFirst(restrictCommand.count)) }
    }

    /// Whether psql stopped because it does not know `\restrict`. Status 1 is
    /// for the arguments; an error in the script gives 3.
    static func lacksRestrictedMode(_ output: ExternalToolOutput) -> Bool {
        guard output.terminationStatus == 1 else { return false }
        let errors = String(decoding: output.standardError, as: UTF8.self)
        return errors.split(whereSeparator: \.isNewline).contains { $0.hasSuffix("invalid command \\restrict") }
    }

    /// The flags among `arguments` that change what a run does to the
    /// database, in the order given: the ones a confirmation shows, and the
    /// ones a run must still carry, unchanged, when the tool starts.
    static func notableFlags(in arguments: [String]) -> [String] {
        arguments.filter(notableFlagNames.contains)
    }

    private static let notableFlagNames: Set<String> = [
        "--clean", "--if-exists", "--no-owner", "--no-privileges",
        "--single-transaction", "ON_ERROR_STOP=1", "--force", "-bail",
    ]

    /// Throws for a tool that has no option to wrap a script in a single
    /// transaction.
    static func checkSingleTransaction(for executable: CLIExecutable) throws {
        if executable == .mysql || executable == .sqlite3 {
            throw CLIScriptOptionError.singleTransactionUnsupported(executable)
        }
    }

    /// Whether `line` is an error psql reports itself rather than relays
    /// from the server: "psql: error: " before the script starts,
    /// "psql:<file>:<line>: error: " while it runs.
    private static func isPsqlClientError(_ line: Substring) -> Bool {
        line.prefixMatch(of: #/psql:(?:.*:\d+:)? error: /#) != nil
    }

    /// Start of the line psql prints after a script that runs past
    /// failures; LAST_ERROR_SQLSTATE follows it.
    static let psqlLastErrorMarker = "berrydb-last-error-sqlstate="

    /// Why an imported script failed, or nil when it succeeded, from what
    /// the client tool run with `buildArguments(scriptOptions:)` reported.
    public static func scriptFailure(
        for executable: CLIExecutable,
        scriptOptions: CLIScriptOptions,
        terminationStatus: Int32,
        standardOutput: String,
        standardError: String
    ) -> String? {
        let errors = standardError.trimmingCharacters(in: .whitespacesAndNewlines)
        let reported = errors.isEmpty ? nil : errors
        if terminationStatus != 0 {
            return reported ?? "\(executable.binaryName) exited with status \(terminationStatus)"
        }
        switch executable {
        case .psql where !scriptOptions.psqlStopsOnError:
            // The last marker line is psql's own; an earlier one can come
            // from an \echo in the script. A missing marker, as from a psql
            // without LAST_ERROR_SQLSTATE, is not taken as success.
            let sqlState = standardOutput
                .split(whereSeparator: \.isNewline)
                .last(where: { $0.hasPrefix(psqlLastErrorMarker) })?
                .dropFirst(psqlLastErrorMarker.count)
            guard sqlState == "00000" else {
                return reported ?? "psql did not report whether the script's statements succeeded"
            }
            // LAST_ERROR_SQLSTATE tracks only errors the server returned.
            // psql's own failures leave it at 00000 and the exit status at 0
            // when ON_ERROR_STOP is off: a script file it could not open
            // ("psql: error: <file>: No such file or directory"), and inside
            // the script an \i of a missing file, a \copy from a missing
            // file or an unknown meta-command
            // ("psql:<file>:<line>: error: ..."). Seen with the psql 19.0
            // client against PostgreSQL 16. Server messages carry an
            // uppercase severity ("ERROR:", "NOTICE:"), so the lowercase
            // "error:" picks out psql's own. The run sets LC_ALL=C so the
            // word is not translated.
            let clientFailed = errors
                .split(whereSeparator: \.isNewline)
                .contains(where: isPsqlClientError)
            return clientFailed ? errors : nil
        case .mysql where !scriptOptions.stopOnError:
            // The client starts each failure's line with an untranslated
            // "ERROR": "ERROR 1146 (42S02) at line 3: ..." for a statement
            // the server rejected, and "ERROR at line 2: ..." for one it
            // rejected itself, such as a bare DELIMITER. Seen with the
            // mysql 8.4 and mariadb 11.8 clients under --force, which
            // exited 0 in both cases.
            let failed = errors
                .split(whereSeparator: \.isNewline)
                .contains { $0.hasPrefix("ERROR") }
            return failed ? errors : nil
        default:
            return nil
        }
    }

    /// `-d` value that libpq reads as this database name and nothing else.
    /// psql and pg_restore hand -d to libpq as a connection string when it
    /// contains "=" or starts with postgresql://, and its keywords then
    /// override -h, -p and the PG environment: psql 16.16 given
    /// `-h 127.0.0.1 -d postgresql://h/x` tried to resolve the host h. A
    /// quoted dbname keyword holds the name as one value, with backslashes
    /// and single quotes escaped by a backslash. Given -d "dbname='...'",
    /// psql 16.16 reached databases named "we'ird\db host=127.0.0.2 x" and
    /// "postgresql://h/x" on the -h host, and pg_restore 16.16 restored
    /// into the first. A backslash or single quote is found by Unicode
    /// scalar: followed by a combining mark it is one `Character` that
    /// equals neither, and libpq reads the quote on its own. psql 19.0 given
    /// -d "dbname='x'" U+0301 " host=h'" stopped the value at the quote and
    /// failed with `missing "=" after` U+0301.
    /// https://www.postgresql.org/docs/current/libpq-connect.html#LIBPQ-CONNSTRING-KEYWORD-VALUE
    static func libpqDatabaseConninfo(_ database: String) -> String {
        var escaped = String.UnicodeScalarView()
        for scalar in database.unicodeScalars {
            if scalar == "\\" || scalar == "'" { escaped.append("\\") }
            escaped.append(scalar)
        }
        return "dbname='\(String(escaped))'"
    }

    /// Arguments and environment that make a client tool reach the same
    /// server as the session's driver, with TLS settings taken from the
    /// profile instead of the tool's defaults. `tunnelLocalPort` is the local
    /// end of the session's SSH tunnel, nil when the session has none.
    /// The password goes into a file only the user can read, never into an
    /// argument, which `ps` shows to every local user, nor into the
    /// environment; see `ClientPasswordFile`. `passwordFile` writes that
    /// file and returns where it is; it runs last, and only for a profile
    /// with a password, so a run that is refused leaves no password on
    /// disk. `systemTrustRoots` writes the keychain's trusted roots to a
    /// file; it runs only when the tool verifies the server without a CA
    /// file from the profile. Both files are listed in the result's
    /// `temporaryFiles`; when this throws, any already written is removed.
    /// `mysqlClient` is the flavour of the mysql binary that will run, nil
    /// when it was not recognised; it has no default so that a `.mysql`
    /// caller cannot leave it out by accident. `database` is the one the tool
    /// starts in, nil for the profile's.
    static func invocation(
        for executable: CLIExecutable,
        fileURL: URL,
        config: ConnectionConfig,
        database: StatementDatabase? = nil,
        mysqlClient: MySQLClientFlavor?,
        tunnelLocalPort: Int?,
        inheritedEnvironment: [String: String],
        clean: Bool = false,
        skipOwnershipAndPrivileges: Bool = false,
        scriptOptions: CLIScriptOptions = CLIScriptOptions(),
        systemTrustRoots: () throws -> URL,
        passwordFile: (ClientPasswordFile) throws -> URL
    ) throws -> CLIInvocation {
        if scriptOptions.singleTransaction {
            try checkSingleTransaction(for: executable)
        }
        try config.checkTLSChoice()
        var temporaryFiles: [URL] = []
        var isReady = false
        defer { if !isReady { temporaryFiles.forEach(ToolRunFile.remove) } }
        let config = try config.forClientTool { roots in
            let directory = FileManager.default.temporaryDirectory
            let file = try KeychainTrustRoots.writePEMFile(in: directory, certificates: roots)
            temporaryFiles.append(file)
            return file.path
        }
        let effective = config.throughTunnel(localPort: tunnelLocalPort)
        let user = config.username ?? driverDefaultUser(for: executable)
        var environment = withoutPasswordVariables(inheritedEnvironment)
        var leadingArguments: [String] = []
        var password: ClientPasswordFile?
        let host: String?
        switch executable {
        case .psql, .pg_restore:
            // Through a tunnel libpq dials `hostaddr` and still checks the
            // server certificate against `host`, so verify-full keeps
            // verifying the profile's host name instead of 127.0.0.1.
            // https://www.postgresql.org/docs/current/libpq-connect.html#LIBPQ-CONNECT-HOSTADDR
            // Verified with psql 19.0 against PostgreSQL 16 and a
            // certificate for one DNS name: host set to that name with
            // hostaddr 127.0.0.1 connected under verify-full, another
            // host name was rejected as not matching the certificate.
            // The profile alone decides where and how libpq connects, as it
            // does for the driver, so every inherited libpq variable is
            // removed rather than only the ones set below. A service named by
            // PGSERVICE overrides PGHOSTADDR: with a service file setting
            // hostaddr=127.0.0.2 and PGHOSTADDR=127.0.0.1, psql 19.0 dialed
            // 127.0.0.2. Others such as PGSSLSNI or PGSSLCRL change how the
            // certificate is checked.
            // https://www.postgresql.org/docs/current/libpq-envars.html
            environment = environment.filter { !$0.key.hasPrefix("PG") }
            host = config.host
            if tunnelLocalPort != nil {
                environment["PGHOSTADDR"] = effective.host
            }
            // Made before the keychain's roots are exported, so a password
            // the file cannot hold leaves no file behind. libpq looks the
            // line up by the -h, -p and -U values `buildArguments` passes
            // under the same conditions; through a tunnel that is the
            // profile's host with the tunnel's port.
            if let secret = config.password, !secret.isEmpty {
                password = try ClientPasswordFile.pgpass(
                    host: host.flatMap { $0.isEmpty ? nil : $0 },
                    port: effective.port.flatMap { $0 > 0 ? $0 : nil },
                    user: user.flatMap { $0.isEmpty ? nil : $0 },
                    password: secret, for: executable
                )
            }
            let rootsFile: URL?
            if config.tlsMode.verifiesCertificate, config.caCertPath == nil {
                let file = try systemTrustRoots()
                temporaryFiles.append(file)
                rootsFile = file
            } else {
                rootsFile = nil
            }
            environment.merge(libpqTLSEnvironment(config, systemTrustRoots: rootsFile)) { _, profile in profile }
            // PGRestoreOutcome matches pg_restore's untranslated summary
            // line, and scriptFailure matches psql's untranslated "error:".
            // A psql built with translations printed "psql: erreur :" given
            // LANGUAGE=fr, and English again once LC_ALL=C was set (psql 16
            // of the postgres:16 image). psql derives its client encoding
            // from the locale only when standard input and output are both
            // a terminal (psql(1), "Connecting to a Database"), and here they
            // are pipes or files, so the C locale does not change how the
            // script's text is sent: with LC_ALL=C, psql 19.0 reading a
            // piped script reported client_encoding UTF8 and returned "é"
            // intact.
            environment["LC_ALL"] = "C"
        case .mysql:
            // The driver always dials TCP, and a tunnel listens on
            // 127.0.0.1. Without --protocol=TCP the client reads the host
            // localhost as its Unix socket.
            // https://dev.mysql.com/doc/refman/8.4/en/connecting.html
            host = effective.host
            // Option files can set a protocol, a CA directory loaded next
            // to --ssl-ca, or a TLS server name, so none is read: with a
            // ~/.my.cnf [client] group setting host, mysql 8.4.13 dialed
            // that host when no -h was given, and with --no-defaults it did
            // not. --no-defaults must come first. A profile with a password
            // gets --defaults-file in its place, further down: that reads
            // the one file named and no other, so it keeps the same
            // promise. --defaults-extra-file would not, since the global
            // option files are still read with it. The login path file is
            // read under both options: one created by mysql_config_editor
            // with a host redirected mysql 8.4.13 under --no-defaults, and
            // MYSQL_TEST_LOGIN_FILE=/dev/null stopped it. The variable is
            // used instead of --no-login-paths, which the MySQL 8.0 manual
            // does not list among the option-file options.
            // https://dev.mysql.com/doc/refman/8.4/en/option-file-options.html
            // https://dev.mysql.com/doc/refman/8.0/en/option-file-options.html
            leadingArguments = ["--no-defaults", "--protocol=TCP"]
            if let secret = config.password, !secret.isEmpty {
                password = try ClientPasswordFile.mysqlOptionFile(password: secret, for: executable)
            }
            environment = withoutMySQLClientVariables(environment)
            environment["MYSQL_TEST_LOGIN_FILE"] = "/dev/null"
            if let mysqlClient {
                // Checked before the keychain's roots are exported, so a
                // refused profile leaves no file behind.
                leadingArguments += try mysqlTLSModeArguments(config, client: mysqlClient, dialedHost: effective.host)
                let rootsFile: URL?
                if config.tlsMode.verifiesCertificate, config.caCertPath == nil {
                    let file = try systemTrustRoots()
                    temporaryFiles.append(file)
                    rootsFile = file
                } else {
                    rootsFile = nil
                }
                leadingArguments += mysqlTLSFileArguments(config, systemTrustRoots: rootsFile)
            } else if config.tlsMode == .require || config.tlsMode.verifiesCertificate {
                throw MySQLClientTLSError.unrecognizedClient
            }
            // An unrecognised client, such as MySQL 5.7's, whose TLS options
            // were not checked here, gets none. Under disable and prefer the
            // profile promises no protection that the client's own defaults
            // can take away, so it still runs; the other modes stop above.
        case .sqlite3:
            host = nil
        }
        let opened: String? = if let database {
            database.name
        } else if config.driver == .sqlite {
            config.filePath ?? config.database
        } else {
            config.database
        }
        let arguments = buildArguments(
            for: executable,
            fileURL: fileURL,
            host: host,
            port: effective.port,
            database: opened,
            user: user,
            clean: clean,
            skipOwnershipAndPrivileges: skipOwnershipAndPrivileges,
            scriptOptions: scriptOptions
        )
        if let password {
            let file = try passwordFile(password)
            temporaryFiles.append(file)
            switch executable {
            case .psql, .pg_restore:
                environment["PGPASSFILE"] = file.path
            case .mysql:
                // In place of --no-defaults, which must come first too.
                leadingArguments[0] = "--defaults-file=\(file.path)"
            case .sqlite3:
                break
            }
        }
        isReady = true
        return CLIInvocation(arguments: leadingArguments + arguments, environment: environment, temporaryFiles: temporaryFiles)
    }

    /// The variables that hand a client a password. No tool is given one:
    /// the profile's password travels in a file, and one inherited from the
    /// app's own environment belongs to no profile.
    static let passwordVariables: Set<String> = ["PGPASSWORD", "MYSQL_PWD"]

    static func withoutPasswordVariables(_ environment: [String: String]) -> [String: String] {
        environment.filter { !passwordVariables.contains($0.key) }
    }

    /// `environment` without the variables the mysql and mariadb clients
    /// read, as the libpq ones are removed for psql: MYSQL_HOST and
    /// MYSQL_TCP_PORT redirect the client, LIBMYSQL_ENABLE_CLEARTEXT_PLUGIN
    /// lets it send the password in clear, LIBMYSQL_PLUGINS loads plugins,
    /// and an inherited MYSQL_PWD would log in with a password the profile
    /// does not hold.
    /// https://dev.mysql.com/doc/refman/8.4/en/environment-variables.html
    static func withoutMySQLClientVariables(_ environment: [String: String]) -> [String: String] {
        environment.filter {
            !$0.key.hasPrefix("MYSQL") && !$0.key.hasPrefix("LIBMYSQL") && !$0.key.hasPrefix("MARIADB")
        }
    }

    /// The user the session's driver logs in as when the profile names
    /// none (PostgresDriverConnection and MySQLDriverConnection). Without
    /// -U or -u the clients use the OS user instead: run as the OS user
    /// nobody, psql 16.16 asked for role "nobody" and mysql 8.4 tried to log in
    /// as 'nobody'.
    static func driverDefaultUser(for executable: CLIExecutable) -> String? {
        switch executable {
        case .psql, .pg_restore: "postgres"
        case .mysql: "root"
        case .sqlite3: nil
        }
    }

    /// mysql options that select TLS and how the server is verified,
    /// matching the driver's TLS handling for the profile. Throws when
    /// MariaDB's client cannot enforce the profile's mode.
    ///
    /// Through a tunnel the client dials 127.0.0.1. Oracle's client checks
    /// the host name against the host it dials: it passes `-h` to
    /// X509_VERIFY_PARAM_set1_ip_asc or set1_host, and --tls-sni-servername
    /// only sets the TLS server name (sql-common/client.cc and
    /// vio/viosslfactories.cc at mysql-8.4.7). With mysql 8.4.13,
    /// VERIFY_IDENTITY against an IP host and a certificate for one DNS name
    /// failed with --tls-sni-servername set to that name. The driver checks
    /// the same address: with an IP host MySQLNIO 1.9.1 passes no server
    /// name, and swift-nio-ssl 2.37.2 then matches the certificate against
    /// the peer's IP address (NIOSSLHandler.validateHostname). So under
    /// verify-full through a tunnel both accept only a certificate that
    /// lists 127.0.0.1: through an SSH tunnel to MySQL 8.4.13, the driver
    /// and mysql 8.4.13 both rejected a certificate naming only the
    /// server's DNS name and both accepted one that also listed
    /// IP:127.0.0.1.
    ///
    /// The driver negotiates TLS only when the server offers it, in every
    /// mode (MySQLConnectionHandler in MySQLNIO 1.9.1). The client is held
    /// to the profile instead: REQUIRED and the verifying modes fail against
    /// a server without TLS.
    ///
    /// MariaDB's client has no mode option. Checked with the clients of the
    /// mariadb 10.11.20, 11.4.14 and 11.8.10 images against MySQL 8.4.13:
    /// --ssl falls back to plain text when the server has no TLS;
    /// --ssl-verify-server-cert fails then, and checks the chain against
    /// --ssl-ca and the host name; --skip-ssl-verify-server-cert with
    /// --ssl-ca checked the chain in 10.11 but accepted a certificate from
    /// an untrusted CA in 11.4 and 11.8. So prefer and verify-full map
    /// exactly, while require has no equivalent. One more exception:
    /// Connector/C 3.4 skips the host name check when the host is exactly
    /// 127.0.0.1 or ::1 (is_local_connection in plugins/auth/my_auth.c at
    /// v3.4.5), and the 11.4 and 11.8 clients dialing 127.0.0.1 accepted a
    /// certificate naming only another host. Verify-full is refused for
    /// those hosts, which every tunnel dials.
    ///
    /// Verify-ca uses the verify-full options, which are never weaker than
    /// verify-ca and may be stricter. With --ssl-ca set, the 10.11, 11.4
    /// and 11.8 clients rejected a certificate from another CA and a server
    /// without TLS, on 127.0.0.1 and on another host. A certificate from the
    /// trusted CA naming another host was accepted on 127.0.0.1 by 11.4 and
    /// 11.8, which is verify-ca, and rejected everywhere else, so a
    /// verify-ca profile whose certificate does not name the host it dials
    /// fails with MariaDB's client, except 11.4 and later through a tunnel.
    /// Against a MariaDB 11.4 server, whose self-signed certificate the
    /// 11.4 and 11.8 clients accepted under --ssl-verify-server-cert alone,
    /// both rejected it once --ssl-ca named another CA, on 127.0.0.1 and by
    /// host name, so that fallback does not apply here.
    /// https://dev.mysql.com/doc/refman/8.4/en/connection-options.html#option_general_ssl-mode
    /// https://mariadb.com/docs/server/clients-and-utilities/mariadb-client/mariadb-command-line-client
    static func mysqlTLSModeArguments(_ config: ConnectionConfig, client: MySQLClientFlavor, dialedHost: String?) throws -> [String] {
        switch (client, config.tlsMode) {
        case (.oracle, .disable): return ["--ssl-mode=DISABLED"]
        case (.oracle, .prefer): return ["--ssl-mode=PREFERRED"]
        case (.oracle, .require): return ["--ssl-mode=REQUIRED"]
        case (.oracle, .verifyCA): return ["--ssl-mode=VERIFY_CA"]
        case (.oracle, .verifyFull): return ["--ssl-mode=VERIFY_IDENTITY"]
        case (.mariaDB, .disable): return ["--skip-ssl"]
        case (.mariaDB, .prefer): return ["--ssl", "--skip-ssl-verify-server-cert"]
        case (.mariaDB, .require):
            throw MySQLClientTLSError.requireUnsupportedByMariaDB
        case (.mariaDB, .verifyCA):
            return ["--ssl", "--ssl-verify-server-cert"]
        case (.mariaDB, .verifyFull):
            if dialedHost == "127.0.0.1" || dialedHost == "::1" {
                throw MySQLClientTLSError.hostCheckSkippedByMariaDB
            }
            return ["--ssl", "--ssl-verify-server-cert"]
        }
    }

    /// The CA file and client identity for mysql, which both clients take
    /// under the same option names. A CA file is passed only in the
    /// verifying modes. Oracle's client then loads that file alone; without
    /// one it would fall back to OpenSSL's compiled-in locations
    /// (vio/viosslfactories.cc at mysql-8.4.7). `systemTrustRoots` is the
    /// keychain's roots exported to a file, set when the profile verifies
    /// the server without a CA file of its own.
    static func mysqlTLSFileArguments(_ config: ConnectionConfig, systemTrustRoots: URL?) -> [String] {
        var arguments: [String] = []
        if config.tlsMode.verifiesCertificate, let caFile = config.caCertPath ?? systemTrustRoots?.path {
            arguments.append("--ssl-ca=\(caFile)")
        }
        // Same condition as the driver's client identity: both files set and
        // TLS not disabled. No key passphrase is passed: Oracle's client asks
        // for one on a terminal, which the app does not have, and the driver
        // loads the key without a passphrase too.
        // https://dev.mysql.com/doc/refman/8.4/en/connection-options.html#option_general_ssl-key
        if config.tlsMode != .disable,
           let cert = config.clientCertPath, !cert.isEmpty,
           let key = config.clientKeyPath, !key.isEmpty {
            arguments += ["--ssl-cert=\(cert)", "--ssl-key=\(key)"]
        }
        return arguments
    }

    /// A path that never exists: stat fails with ENOTDIR, since /dev/null
    /// is not a directory.
    static let libpqAbsentFile = "/dev/null/absent"

    /// libpq settings matching the driver's TLS handling for the profile.
    /// `systemTrustRoots` is the keychain's roots exported to a file, set
    /// when the profile verifies the server without a CA file of its own;
    /// the driver then checks against the same keychain.
    /// https://www.postgresql.org/docs/current/libpq-connect.html#LIBPQ-CONNECT-SSLROOTCERT
    static func libpqTLSEnvironment(_ config: ConnectionConfig, systemTrustRoots: URL?) -> [String: String] {
        var environment: [String: String] = [:]
        switch config.tlsMode {
        case .disable: environment["PGSSLMODE"] = "disable"
        case .prefer: environment["PGSSLMODE"] = "prefer"
        case .require: environment["PGSSLMODE"] = "require"
        case .verifyCA: environment["PGSSLMODE"] = "verify-ca"
        case .verifyFull: environment["PGSSLMODE"] = "verify-full"
        }
        guard config.tlsMode != .disable else { return environment }
        // Unset, each of these falls back to a file in ~/.postgresql, which
        // the driver never reads: root.crt makes require verify the server,
        // postgresql.crt and postgresql.key send a client certificate in
        // every mode, and root.crl adds a revocation check. An empty value
        // counts as unset, so an absent file stands in for each. With
        // libpq 16.16 and such files in HOME, require failed against an
        // unrelated root.crt, every mode failed on an unreadable
        // postgresql.crt, and with these variables set to the absent file
        // prefer and require connected without verifying, and verify-full
        // still checked the chain against its own root file and rejected a
        // server from another CA.
        // https://www.postgresql.org/docs/current/libpq-ssl.html#LIBPQ-SSL-FILEUSAGE
        environment["PGSSLROOTCERT"] = config.tlsMode.verifiesCertificate
            ? config.caCertPath ?? systemTrustRoots?.path
            : libpqAbsentFile
        environment["PGSSLCRL"] = libpqAbsentFile
        // Same condition as the driver's client identity: both files set and
        // TLS not disabled.
        if let cert = config.clientCertPath, !cert.isEmpty,
           let key = config.clientKeyPath, !key.isEmpty {
            environment["PGSSLCERT"] = cert
            environment["PGSSLKEY"] = key
        } else {
            environment["PGSSLCERT"] = libpqAbsentFile
            environment["PGSSLKEY"] = libpqAbsentFile
        }
        return environment
    }
}
