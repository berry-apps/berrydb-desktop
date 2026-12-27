import BerryDriverKit
import Foundation
import Testing
@testable import BerryCore

@Suite("CLI script import options and outcome")
struct CLIScriptOptionsTests {
    private let file = URL(fileURLWithPath: "/tmp/dump.sql")
    private let passwords = PasswordFileRecorder()

    private func arguments(_ executable: CLIExecutable, _ options: CLIScriptOptions) -> [String] {
        SQLCLIImporter.buildArguments(
            for: executable, fileURL: file, host: "db.example", port: 5432,
            database: executable == .sqlite3 ? "/tmp/target.db" : "appdb", user: "app",
            scriptOptions: options
        )
    }

    private func config(_ driver: DriverID) -> ConnectionConfig {
        ConnectionConfig(
            driver: driver, name: "db",
            filePath: driver == .sqlite ? "/tmp/target.db" : nil,
            host: "db.example", port: 5432,
            username: "app", password: "s3cret", database: "appdb",
            tlsMode: .disable
        )
    }

    // MARK: - psql

    @Test("psql never reads a psqlrc file", arguments: [true, false], [true, false])
    func psqlSkipsPsqlrc(stopOnError: Bool, singleTransaction: Bool) {
        let args = arguments(.psql, CLIScriptOptions(stopOnError: stopOnError, singleTransaction: singleTransaction))
        #expect(args.contains("-X"))
    }

    @Test("psql stops at the first failed statement when asked to")
    func psqlStopsOnError() {
        let args = arguments(.psql, CLIScriptOptions(stopOnError: true, singleTransaction: false))
        #expect(args.contains("ON_ERROR_STOP=1"))
        #expect(!args.contains("--single-transaction"))
        #expect(args.suffix(2) == ["-f", "-"])
    }

    @Test("psql in a single transaction stops at the first failure even when errors should not stop the import", arguments: [true, false])
    func psqlSingleTransaction(stopOnError: Bool) {
        let args = arguments(.psql, CLIScriptOptions(stopOnError: stopOnError, singleTransaction: true))
        #expect(args.contains("--single-transaction"))
        #expect(args.contains("ON_ERROR_STOP=1"))
        #expect(args.suffix(2) == ["-f", "-"])
    }

    @Test("psql that continues past errors reports the last error's SQLSTATE after the script")
    func psqlContinueReportsLastError() throws {
        let args = arguments(.psql, CLIScriptOptions(stopOnError: false, singleTransaction: false))
        #expect(!args.contains("ON_ERROR_STOP=1"))
        #expect(!args.contains("--single-transaction"))
        #expect(args.last == "\\echo \(SQLCLIImporter.psqlLastErrorMarker):LAST_ERROR_SQLSTATE")
        let output = try #require(args.firstIndex(of: "-o"))
        #expect(args[output + 1] == "/dev/null")
    }

    /// The commands before and after the script, in the order psql runs them.
    /// A psql without the restricted mode has to stop at the first one, so a
    /// run past failures turns that on only afterwards.
    @Test func psqlReadsTheScriptInRestrictedMode() throws {
        func commands(_ options: CLIScriptOptions) throws -> [String] {
            let args = arguments(.psql, options)
            let key = try #require(SQLCLIImporter.scriptKey(in: args))
            #expect(key.count == 32 && key.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) })
            let taken = args.indices.filter { args[$0] == "-c" || args[$0] == "-f" }
            return taken.map { args[$0 + 1].replacing(key, with: "KEY") }
        }
        #expect(try commands(CLIScriptOptions(stopOnError: true)) == ["\\restrict KEY", "-"])
        let past = CLIScriptOptions(stopOnError: false)
        #expect(try commands(past).dropLast() == [
            "\\restrict KEY", "\\unrestrict KEY", "\\set ON_ERROR_STOP 0", "\\restrict KEY", "-", "\\unrestrict KEY",
        ])
        #expect(arguments(.psql, past).contains("ON_ERROR_STOP=on"))
        #expect(SQLCLIImporter.scriptKey(in: arguments(.psql, past)) != SQLCLIImporter.scriptKey(in: arguments(.psql, past)))
    }

    /// What psql 12.22 printed, and a script whose statement fails.
    @Test func aPsqlWithoutRestrictedModeIsTold() {
        func isOld(_ status: Int32, _ errors: String) -> Bool {
            SQLCLIImporter.lacksRestrictedMode(ExternalToolOutput(terminationStatus: status, standardError: Data(errors.utf8)))
        }
        #expect(isOld(1, "invalid command \\restrict\n"))
        #expect(!isOld(3, "invalid command \\restrict\n"))
        #expect(!isOld(1, "psql: error: connection to server failed\n"))
    }

    // MARK: - mysql and sqlite3

    @Test("mysql and sqlite3 run with their own commands off", arguments: [true, false])
    func otherClientsRunWithTheirCommandsOff(stopOnError: Bool) {
        #expect(arguments(.mysql, CLIScriptOptions(stopOnError: stopOnError)).contains("--binary-mode"))
        #expect(arguments(.sqlite3, CLIScriptOptions(stopOnError: stopOnError)).contains("-safe"))
    }

    @Test("mysql continues past errors only when the import should")
    func mysqlForce() {
        #expect(!arguments(.mysql, CLIScriptOptions(stopOnError: true)).contains("--force"))
        #expect(arguments(.mysql, CLIScriptOptions(stopOnError: false)).contains("--force"))
    }

    /// The rest of a script must not run on a connection that lacks what the
    /// script had set up.
    @Test(arguments: [true, false])
    func mysqlNeverConnectsAgain(stopOnError: Bool) {
        #expect(arguments(.mysql, CLIScriptOptions(stopOnError: stopOnError)).contains("--skip-reconnect"))
    }

    @Test("sqlite3 stops at the first failed statement when asked to")
    func sqliteBail() {
        #expect(arguments(.sqlite3, CLIScriptOptions(stopOnError: true)) == ["-bail", "-safe", "/tmp/target.db"])
        #expect(arguments(.sqlite3, CLIScriptOptions(stopOnError: false)) == ["-safe", "/tmp/target.db"])
    }

    @Test(
        "A client without a single-transaction option refuses to run a wrapped import",
        arguments: [(CLIExecutable.mysql, DriverID.mysql), (.sqlite3, .sqlite)]
    )
    func singleTransactionUnsupported(executable: CLIExecutable, driver: DriverID) {
        #expect(throws: CLIScriptOptionError.singleTransactionUnsupported(executable)) {
            try SQLCLIImporter.invocation(
                for: executable, fileURL: file, config: config(driver),
                mysqlClient: executable == .mysql ? .oracle : nil,
                tunnelLocalPort: nil, inheritedEnvironment: [:],
                scriptOptions: CLIScriptOptions(stopOnError: true, singleTransaction: true),
                systemTrustRoots: { URL(fileURLWithPath: "/tmp/unused.pem") }, passwordFile: passwords.write
            )
        }
    }

    @Test("The options reach the arguments of a full invocation")
    func invocationCarriesOptions() throws {
        let invocation = try SQLCLIImporter.invocation(
            for: .psql, fileURL: file, config: config(.postgres),
            mysqlClient: nil, tunnelLocalPort: nil, inheritedEnvironment: [:],
            scriptOptions: CLIScriptOptions(stopOnError: true, singleTransaction: true),
            systemTrustRoots: { URL(fileURLWithPath: "/tmp/unused.pem") }, passwordFile: passwords.write
        )
        #expect(invocation.arguments.contains("--single-transaction"))
        #expect(invocation.arguments.contains("ON_ERROR_STOP=1"))
    }

    // MARK: - Outcome

    private func failure(
        _ executable: CLIExecutable,
        _ options: CLIScriptOptions,
        status: Int32,
        stdout: String = "",
        stderr: String = ""
    ) -> String? {
        SQLCLIImporter.scriptFailure(
            for: executable, scriptOptions: options,
            terminationStatus: status, standardOutput: stdout, standardError: stderr
        )
    }

    @Test("A non-zero exit status is a failure that shows the client's errors")
    func nonZeroExit() {
        let stderr = "psql:dump.sql:4: ERROR:  relation \"nope\" does not exist\n"
        #expect(failure(.psql, CLIScriptOptions(), status: 3, stderr: stderr) == "psql:dump.sql:4: ERROR:  relation \"nope\" does not exist")
        #expect(failure(.mysql, CLIScriptOptions(), status: 1) == "mysql exited with status 1")
    }

    @Test("psql stopping on errors succeeds on exit status 0, notices on stderr included")
    func psqlStopModeSuccess() {
        #expect(failure(.psql, CLIScriptOptions(stopOnError: true), status: 0, stderr: "psql:dump.sql:3: NOTICE:  hello\n") == nil)
    }

    @Test("psql that continued past errors fails when its last error is set, even on exit status 0")
    func psqlContinueModeOutcome() {
        let options = CLIScriptOptions(stopOnError: false)
        let marker = SQLCLIImporter.psqlLastErrorMarker
        let stderr = "psql:dump.sql:4: ERROR:  relation \"nope\" does not exist"
        #expect(failure(.psql, options, status: 0, stdout: "user output\n\(marker)00000\n", stderr: "psql:dump.sql:3: NOTICE:  hi") == nil)
        #expect(failure(.psql, options, status: 0, stdout: "\(marker)42P01\n", stderr: stderr) == stderr)
        // An \echo of the marker from the script itself precedes psql's own.
        #expect(failure(.psql, options, status: 0, stdout: "\(marker)00000\n\(marker)42P01\n", stderr: stderr) == stderr)
        #expect(failure(.psql, options, status: 0, stdout: "", stderr: "") != nil)
    }

    @Test(
        "psql that continued past errors fails when psql itself reported an error, though no statement failed",
        arguments: [
            "psql: error: /tmp/dump.sql: No such file or directory",
            "psql:<stdin>:2: error: missing.sql: No such file or directory",
            "psql:/tmp/inc.sql:7: error: invalid command \\nosuchcmd",
        ]
    )
    func psqlContinueModeClientError(stderr: String) {
        let options = CLIScriptOptions(stopOnError: false)
        let stdout = "\(SQLCLIImporter.psqlLastErrorMarker)00000\n"
        let notice = "psql:<stdin>:1: NOTICE:  hello\n"
        #expect(failure(.psql, options, status: 0, stdout: stdout, stderr: notice + stderr) == (notice + stderr).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @Test("psql that continued past errors succeeds when stderr holds only server notices and warnings")
    func psqlContinueModeNoticesOnly() {
        let options = CLIScriptOptions(stopOnError: false)
        let stdout = "\(SQLCLIImporter.psqlLastErrorMarker)00000\n"
        let stderr = "psql:<stdin>:1: NOTICE:  table \"t\" does not exist, skipping\npsql:<stdin>:2: WARNING:  there is no transaction in progress\n"
        #expect(failure(.psql, options, status: 0, stdout: stdout, stderr: stderr) == nil)
    }

    @Test("mysql that continued past errors fails when it printed an error, even on exit status 0")
    func mysqlForceOutcome() {
        let options = CLIScriptOptions(stopOnError: false)
        let stderr = "ERROR 1146 (42S02) at line 3: Table 'd.nope' doesn't exist"
        #expect(failure(.mysql, options, status: 0, stderr: stderr) == stderr)
        let mariaDB = "--------------\nINSERT INTO nope VALUES (1)\n--------------\n\n\(stderr)"
        #expect(failure(.mysql, options, status: 0, stderr: mariaDB) == mariaDB)
        let clientSide = "ERROR at line 2: DELIMITER must be followed by a 'delimiter' character or string"
        #expect(failure(.mysql, options, status: 0, stderr: clientSide) == clientSide)
        #expect(failure(.mysql, options, status: 0, stderr: "") == nil)
    }
}
