@testable import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing
@testable import BerryUI

@Suite("ImportSQLSheet Tests")
struct ImportSQLSheetTests {
    @Test("Import options default to pureSwift and stopOnError")
    func testDefaultOptions() {
        let options = ImportSQLOptions()
        #expect(options.stopOnError == true)
        #expect(options.useCLIIfAvailable == false)
        #expect(options.wrapInTransaction == false)
    }

    @Test("Custom options retain configured values")
    func testCustomOptions() {
        let options = ImportSQLOptions(stopOnError: false, useCLIIfAvailable: true, wrapInTransaction: true)
        #expect(options.stopOnError == false)
        #expect(options.useCLIIfAvailable == true)
        #expect(options.wrapInTransaction == true)
    }

    @Test("Import options conform to Equatable")
    func testOptionsEquatable() {
        let opt1 = ImportSQLOptions(stopOnError: true, useCLIIfAvailable: false, wrapInTransaction: true)
        let opt2 = ImportSQLOptions(stopOnError: true, useCLIIfAvailable: false, wrapInTransaction: true)
        let opt3 = ImportSQLOptions(stopOnError: false, useCLIIfAvailable: true, wrapInTransaction: false)
        #expect(opt1 == opt2)
        #expect(opt1 != opt3)
    }

    @Test("A command-line import runs the script the way the options ask", arguments: [true, false], [true, false])
    func cliScriptOptions(stopOnError: Bool, wrapInTransaction: Bool) {
        let options = ImportSQLOptions(stopOnError: stopOnError, useCLIIfAvailable: true, wrapInTransaction: wrapInTransaction)
        #expect(options.cliScriptOptions == CLIScriptOptions(stopOnError: stopOnError, singleTransaction: wrapInTransaction))
    }

    @Test(
        "The transaction toggle applies only where the session supports transactions",
        arguments: [true, false], [true, false]
    )
    func wrapFollowsTheTransactionCapability(transactions: Bool, wrapInTransaction: Bool) {
        let options = ImportSQLOptions(stopOnError: false, useCLIIfAvailable: true, wrapInTransaction: wrapInTransaction)
        let resolved = options.resolved(for: recordedSession(transactions: transactions).0)
        #expect(resolved.wrapInTransaction == (wrapInTransaction && transactions))
        #expect(resolved.cliScriptOptions.singleTransaction == (wrapInTransaction && transactions))
        #expect(resolved.stopOnError == options.stopOnError)
        #expect(resolved.useCLIIfAvailable == options.useCLIIfAvailable)
    }

    @Test("A dialect without transaction statements turns the toggle off whatever the driver reports")
    func wrapNeedsADialectWithTransactions() {
        let (session, _) = recordedSession(transactions: true, dialect: TestSQLDialect(transactions: .none))
        #expect(!ImportSQLOptions(wrapInTransaction: true).resolved(for: session).wrapInTransaction)
    }

    @Test(
        "A direct import sends no transaction statement to a driver without transactions",
        arguments: [true, false]
    )
    @MainActor
    func directImportSendsNoTransactionWithoutTheCapability(stopOnError: Bool) async throws {
        let script = try ImportScriptFile("INSERT INTO t VALUES (1);\nINSERT INTO missing VALUES (2);\nINSERT INTO t VALUES (3);")
        defer { script.remove() }
        let (session, connection) = recordedSession(transactions: false)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let options = ImportSQLOptions(stopOnError: stopOnError, wrapInTransaction: true)
        let result = await ImportSQLSheet.importDirectly(from: script.url, on: session, options: options, report: { _ in })

        let expected = stopOnError
            ? ["INSERT INTO t VALUES (1)", "INSERT INTO missing VALUES (2)"]
            : ["INSERT INTO t VALUES (1)", "INSERT INTO missing VALUES (2)", "INSERT INTO t VALUES (3)"]
        #expect(connection.statements == expected)
        #expect(result.failed == 1)
        #expect(result.executed == (stopOnError ? 1 : 2))
    }

    @Test("A direct import on a driver with transactions runs the script between BEGIN and COMMIT")
    @MainActor
    func directImportWrapsTheScriptWithTheCapability() async throws {
        let script = try ImportScriptFile("INSERT INTO t VALUES (1);\nINSERT INTO t VALUES (2);")
        defer { script.remove() }
        let (session, connection) = recordedSession(transactions: true)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let options = ImportSQLOptions(wrapInTransaction: true)
        let result = await ImportSQLSheet.importDirectly(from: script.url, on: session, options: options, report: { _ in })

        #expect(connection.statements == [
            "BEGIN", "INSERT INTO t VALUES (1)", "INSERT INTO t VALUES (2)", "COMMIT",
        ])
        #expect(result.succeeded)
        #expect(result.executed == 2)
    }

    @Test(
        "A failed statement rolls back a wrapped direct import on a driver with transactions",
        arguments: [true, false]
    )
    @MainActor
    func directImportRollsBackWithTheCapability(stopOnError: Bool) async throws {
        let script = try ImportScriptFile("INSERT INTO t VALUES (1);\nINSERT INTO missing VALUES (2);\nINSERT INTO t VALUES (3);")
        defer { script.remove() }
        let (session, connection) = recordedSession(transactions: true)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let options = ImportSQLOptions(stopOnError: stopOnError, wrapInTransaction: true)
        let result = await ImportSQLSheet.importDirectly(from: script.url, on: session, options: options, report: { _ in })

        // Going on past a failure needs each statement undone on its own.
        let savepoint = "SAVEPOINT berrydb_stmt", release = "RELEASE SAVEPOINT berrydb_stmt"
        let ran = stopOnError
            ? ["INSERT INTO t VALUES (1)", "INSERT INTO missing VALUES (2)"]
            : [
                savepoint, "INSERT INTO t VALUES (1)", release,
                savepoint, "INSERT INTO missing VALUES (2)", "ROLLBACK TO SAVEPOINT berrydb_stmt", release,
                savepoint, "INSERT INTO t VALUES (3)", release,
            ]
        #expect(connection.statements == ["BEGIN"] + ran + ["ROLLBACK"])
        #expect(result.stoppedOnError == stopOnError)
        #expect(result.failed == 1)
        #expect(result.executed == (stopOnError ? 1 : 2))
        #expect(!result.succeeded)
        // The count of executed statements alone reads as if they were saved.
        let note = ImportSQLSheet.wrappedFailureNote(isAtomic: true, kept: 0)
        #expect(result.errorMessage?.hasSuffix("\n" + note) == true)
    }

    @Test("A wrapped import whose COMMIT is refused says that nothing was imported")
    @MainActor
    func wrappedImportReportsARefusedCommit() async throws {
        let script = try ImportScriptFile("INSERT INTO t VALUES (1);\nINSERT INTO t VALUES (2);")
        defer { script.remove() }
        let (session, connection) = recordedSession(transactions: true, replies: [.fails("COMMIT")])
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let options = ImportSQLOptions(wrapInTransaction: true)
        let result = await ImportSQLSheet.importDirectly(from: script.url, on: session, options: options, report: { _ in })

        #expect(connection.statements.suffix(2) == ["COMMIT", "ROLLBACK"])
        #expect(!result.succeeded)
        // Both statements ran, so the count alone reads as if they were saved.
        #expect(result.executed == 2)
        let note = ImportSQLSheet.wrappedFailureNote(isAtomic: true, kept: 0)
        #expect(result.errorMessage?.hasSuffix("\n" + note) == true)
    }

    /// Whether the server saved the script before the connection went is not
    /// known, so the message must not say that it did not.
    @Test("A wrapped import that loses the connection at COMMIT does not say what was saved")
    @MainActor
    func wrappedImportDoesNotGuessAfterALostCommit() async throws {
        let script = try ImportScriptFile("INSERT INTO t VALUES (1);")
        defer { script.remove() }
        let (session, _) = recordedSession(
            transactions: true, replies: [.fails("COMMIT", with: DriverError.connectionLost("closed"))]
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let options = ImportSQLOptions(wrapInTransaction: true)
        let result = await ImportSQLSheet.importDirectly(from: script.url, on: session, options: options, report: { _ in })

        #expect(result.errorMessage == DriverError.connectionLost("closed").localizedDescription)
    }

    @Test("A wrapped import whose BEGIN is refused reports that error alone")
    @MainActor
    func wrappedImportReportsARefusedBegin() async throws {
        let script = try ImportScriptFile("INSERT INTO t VALUES (1);")
        defer { script.remove() }
        let refused = DriverError.queryFailed(message: "refused", code: nil)
        let (session, connection) = recordedSession(transactions: true, replies: [.fails("BEGIN", with: refused)])

        let options = ImportSQLOptions(wrapInTransaction: true)
        let result = await ImportSQLSheet.importDirectly(from: script.url, on: session, options: options, report: { _ in })

        #expect(connection.statements == ["BEGIN"])
        #expect(result.errorMessage == refused.localizedDescription)
    }

    @Test("A transaction statement in a wrapped script is refused with its line")
    @MainActor
    func wrappedImportRefusesTransactionControl() async throws {
        let script = try ImportScriptFile("INSERT INTO t VALUES (1);\n\nCOMMIT;\nINSERT INTO t VALUES (3);")
        defer { script.remove() }
        let (session, connection) = recordedSession(transactions: true)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let options = ImportSQLOptions(wrapInTransaction: true)
        let result = await ImportSQLSheet.importDirectly(from: script.url, on: session, options: options, report: { _ in })

        #expect(connection.statements == ["BEGIN", "INSERT INTO t VALUES (1)", "ROLLBACK"])
        #expect(result.errorMessage?.contains("3") == true)
        #expect(result.stoppedOnError)
    }

    @Test("A script that commits its transaction on MySQL reports what stays applied")
    @MainActor
    func wrappedImportReportsAnImplicitCommit() async throws {
        let script = try ImportScriptFile("CREATE TABLE t (id INT);\nINSERT INTO t VALUES (1);\nINSERT INTO missing VALUES (2);")
        defer { script.remove() }
        let (session, connection) = recordedSession(
            transactions: true, config: ConnectionConfig(driver: .mysql, name: "recorded"),
            dialect: TestSQLDialect(transactions: .mysql), replies: [.fails("RELEASE SAVEPOINT")]
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let options = ImportSQLOptions(wrapInTransaction: true)
        let result = await ImportSQLSheet.importDirectly(from: script.url, on: session, options: options, report: { _ in })

        #expect(!connection.statements.contains("ROLLBACK"))
        #expect(result.failed == 1)
        let note = ImportSQLSheet.wrappedFailureNote(isAtomic: false, kept: 2)
        #expect(result.errorMessage?.hasSuffix("\n" + note) == true)
    }

    @Test(
        "A command-line import asks psql for a single transaction only where the driver supports transactions",
        arguments: [true, false]
    )
    func cliImportFollowsTheTransactionCapability(transactions: Bool) throws {
        let config = ConnectionConfig(
            driver: .postgres, name: "pg", host: "db.example", port: 5432,
            username: "app", database: "appdb", tlsMode: .disable
        )
        let (session, _) = recordedSession(transactions: transactions, config: config)
        let options = ImportSQLOptions(stopOnError: false, useCLIIfAvailable: true, wrapInTransaction: true)

        let (invocation, scriptOptions) = try ImportSQLSheet.cliImport(
            of: URL(fileURLWithPath: "/tmp/dump.sql"), into: session, executable: .psql, mysqlClient: nil,
            options: options, inheritedEnvironment: [:]
        )
        defer { invocation.removeTemporaryFiles() }

        #expect(scriptOptions == CLIScriptOptions(stopOnError: false, singleTransaction: transactions))
        #expect(invocation.arguments.contains("--single-transaction") == transactions)
    }

    /// A session whose connection records every statement and fails the
    /// ones that name the table `missing`.
    private func recordedSession(
        transactions: Bool,
        config: ConnectionConfig = ConnectionConfig(driver: .sqlite, name: "recorded"),
        dialect: any SQLDialect = TestSQLDialect(),
        replies: [RecordedConnection.Reply] = []
    ) -> (Session, RecordedConnection) {
        let connection = RecordedConnection(matching: .contains, replies: replies + [
            .fails("missing", with: DriverError.queryFailed(message: "no such table: missing", code: nil)),
        ])
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: config,
            connection: connection, capabilities: Capabilities(transactions: transactions), dialect: dialect,
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        return (session, connection)
    }

    @Test("No client option without a client located for the driver")
    func cliClientRequiresALocatedClient() {
        #expect(ImportSQLSheet.cliClient(for: .mysql, find: { _ in nil }) == nil)
        #expect(ImportSQLSheet.cliClient(for: .mongodb, find: { _ in URL(fileURLWithPath: "/usr/bin/true") }) == nil)

        let found = ImportSQLSheet.cliClient(for: .mysql, find: { executable in
            executable == .mysql ? URL(fileURLWithPath: "/opt/homebrew/bin/mysql") : nil
        })
        #expect(found?.executable == .mysql)
        #expect(found?.url.path == "/opt/homebrew/bin/mysql")
    }

    @Test(
        "The client toggle shows for a file over 500 MB, or while it is on",
        arguments: [
            (false, nil, false),
            (false, Int64(1024), false),
            (false, Int64(500 * 1024 * 1024), false),
            (false, Int64(500 * 1024 * 1024 + 1), true),
            (true, nil, true),
            (true, Int64(1024), true),
        ] as [(Bool, Int64?, Bool)]
    )
    func showsCLIToggle(useCLIIfAvailable: Bool, fileSize: Int64?, shown: Bool) {
        #expect(ImportSQLSheet.showsCLIToggle(useCLIIfAvailable: useCLIIfAvailable, fileSize: fileSize) == shown)
    }

    @Test("A failed statement's message names the line it starts on")
    func failureMessageNamesTheLine() {
        let message = ImportSQLSheet.failureMessage("syntax error near 'x'", line: 12)
        #expect(message.contains("12"))
        #expect(message.contains("syntax error near 'x'"))
    }

    @Test("A client that cannot wrap the import names the sheet's toggles as they are labelled")
    func singleTransactionUnsupportedMessage() throws {
        // Resolved against vi.lproj: in English the translated message and
        // BerryCore's own description read the same, so only another
        // language shows which of the two the sheet used.
        let path = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj"))
        let vi = try #require(Bundle(path: path))
        let template = "%@ cannot run the import inside a single transaction. Turn off \"%@\", or turn off \"%@\" to import without the command-line client."
        let translated = vi.localizedString(forKey: template, value: nil, table: nil)
        try #require(translated != template)
        let wrap = vi.localizedString(forKey: "Wrap in single transaction", value: nil, table: nil)
        let useCLI = String(format: vi.localizedString(forKey: "Import with %@", value: nil, table: nil), "mysql")

        let error = CLIScriptOptionError.singleTransactionUnsupported(.mysql)
        let message = ImportSQLSheet.cliFailureMessage(error, bundle: vi)
        #expect(message == String(format: translated, "mysql", wrap, useCLI))
        #expect(message != error.localizedDescription)
    }

    @Test("Other command-line import failures keep their own description")
    func otherCLIFailureMessage() {
        let error = NSError(domain: "SQLCLIImporter", code: 1, userInfo: [NSLocalizedDescriptionKey: "psql: error: boom"])
        #expect(ImportSQLSheet.cliFailureMessage(error) == "psql: error: boom")
    }

    @Test("A client's long error output is cut to its first and last lines")
    func longCLIFailureMessageIsCapped() {
        // A continue-on-error psql run prints one ERROR per failed
        // statement and every NOTICE; the error that stopped a run takes
        // its last three lines.
        let notices = (1...5000).map { "psql:/dump.sql:\($0): NOTICE:  table \"t\($0)\" does not exist, skipping" }
        let fatal = [
            "psql:/dump.sql:5001: ERROR:  relation \"missing\" does not exist",
            "LINE 1: SELECT * FROM missing;",
            "                      ^",
        ]
        let stderr = (notices + fatal).joined(separator: "\n")
        let error = NSError(domain: "SQLCLIImporter", code: 3, userInfo: [NSLocalizedDescriptionKey: stderr])

        let lines = ImportSQLSheet.cliFailureMessage(error).components(separatedBy: "\n")
        let head = ImportSQLSheet.cliErrorHeadLines
        let tail = ImportSQLSheet.cliErrorTailLines
        #expect(lines.count == head + 1 + tail)
        #expect(Array(lines.prefix(head)) == Array(notices.prefix(head)))
        let omitted = notices.count + fatal.count - head - tail
        #expect(lines[head] == L("[\(omitted) more lines not shown]"))
        #expect(Array(lines.suffix(3)) == fatal)
    }

    @Test("A client's error output that fits is shown whole")
    func shortCLIFailureMessageIsWhole() {
        let count = ImportSQLSheet.cliErrorHeadLines + 1 + ImportSQLSheet.cliErrorTailLines
        let stderr = (1...count).map { "ERROR 1146 (42S02) at line \($0): Table 'app.t' doesn't exist" }.joined(separator: "\n")
        let error = NSError(domain: "SQLCLIImporter", code: 1, userInfo: [NSLocalizedDescriptionKey: stderr])
        #expect(ImportSQLSheet.cliFailureMessage(error) == stderr)
    }

    @Test("The sheet's strings have a Vietnamese entry")
    func sheetStringsAreLocalized() throws {
        let path = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        for key in [
            "Import with %@",
            "Import failed at line %lld: %@",
            "[%lld more lines not shown]",
            "The transaction was rolled back, so nothing was imported.",
            "A statement in the script committed the transaction, so it could not be rolled back. Statements that stay applied: %lld",
            "MySQL and MariaDB save the import so far at each CREATE, ALTER or DROP, so a rollback cannot undo it.",
            "%@ cannot run the import inside a single transaction. Turn off \"%@\", or turn off \"%@\" to import without the command-line client.",
        ] {
            let missing = "\u{0}missing"
            #expect(bundle.localizedString(forKey: key, value: missing, table: nil) != missing, "vi.lproj has no entry for \(key)")
        }
    }

    @Test("ImportSQLSheet initializes with initialFileURL and onSuccess callback")
    @MainActor
    func testSheetInitWithOptions() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-import-test-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let session = try await ConnectionManager().open(.sqlite(path: path))

        var called = false
        let dummyURL = URL(fileURLWithPath: "/tmp/dummy.sql")
        let sheet = ImportSQLSheet(session: session, initialFileURL: dummyURL, onDismiss: {}, onSuccess: { called = true })
        sheet.onSuccess?()
        #expect(called == true)
    }
}

/// A script file of its own under the temporary directory.
private struct ImportScriptFile {
    let url = URL(fileURLWithPath: NSTemporaryDirectory() + "berrydb-import-\(UUID().uuidString).sql")

    init(_ contents: String) throws {
        try contents.write(to: url, atomically: true, encoding: .utf8)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}

/// A direct import on production is approved once, as a script, by typing
/// the database name. The tests pass their prompter to the import rather
/// than installing it process-wide.
@Suite("ImportSQLSheet production approval")
struct ImportSQLSheetProductionApprovalTests {
    private struct ScriptedPrompter: WritePrompter {
        let typed: String?
        let log: Log

        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            log.append(prompt.level)
            return .approved(typed: typed)
        }
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var levels: [DangerLevel] = []
        var all: [DangerLevel] { lock.withLock { levels } }
        func append(_ level: DangerLevel) { lock.withLock { levels.append(level) } }
    }

    private func productionSession(isProduction: Bool = true) -> (Session, RecordedConnection) {
        let connection = RecordedConnection(matching: .contains)
        let session = Session(
            id: UUID(), profileID: nil, isProduction: isProduction,
            config: ConnectionConfig(driver: .postgres, name: "Shop", database: "shop"),
            connection: connection, capabilities: Capabilities(transactions: false), dialect: TestSQLDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        return (session, connection)
    }

    @MainActor
    @Test func thousandStatementImportAsksOnceForTheDatabaseName() async throws {
        let script = try ImportScriptFile((1...1_000).map { "INSERT INTO t VALUES (\($0));" }.joined(separator: "\n"))
        defer { script.remove() }
        let (session, connection) = productionSession()
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let log = Log()

        let result = await ImportSQLSheet.importDirectly(
            from: script.url, on: session, options: ImportSQLOptions(stopOnError: true),
            presenter: ScriptedPrompter(typed: "shop", log: log), report: { _ in }
        )

        #expect(log.all.count == 1)
        guard case .typedConfirm(let name, .scriptOnProduction) = log.all.first else {
            Issue.record("expected a typed confirmation for the script, got \(String(describing: log.all.first))")
            return
        }
        #expect(name == "shop")
        #expect(result.executed == 1_000)
        #expect(connection.statements.count == 1_000)
    }

    @MainActor
    @Test func wrongDatabaseNameRunsNothing() async throws {
        let script = try ImportScriptFile("INSERT INTO t VALUES (1);\nDROP TABLE t;")
        defer { script.remove() }
        let (session, connection) = productionSession()
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let result = await ImportSQLSheet.importDirectly(
            from: script.url, on: session, options: ImportSQLOptions(stopOnError: true),
            presenter: ScriptedPrompter(typed: "shop2", log: Log()), report: { _ in }
        )

        #expect(!result.succeeded)
        #expect(connection.statements.isEmpty)
    }

    /// A command-line client or `pg_restore` reads the file itself, so its
    /// statements never pass through `QueryService`. The run is approved
    /// before the tool starts, as a direct import is.
    @MainActor
    @Test func clientRunOnProductionAsksForTheDatabaseNameFirst() async throws {
        let script = try ImportScriptFile("DROP TABLE t;")
        defer { script.remove() }
        let (session, _) = productionSession()
        let log = Log()
        var runs = 0

        try await ImportSQLSheet.runApprovedClient(
            reading: script.url, on: session, presenter: ScriptedPrompter(typed: "shop", log: log)
        ) { runs += 1 }

        #expect(runs == 1)
        guard case .typedConfirm(let name, .scriptOnProduction(let file)) = log.all.first, log.all.count == 1 else {
            Issue.record("expected one typed confirmation for the script, got \(log.all)")
            return
        }
        #expect(name == "shop")
        #expect(file == script.url.lastPathComponent)
    }

    @MainActor
    @Test func clientRunWithTheWrongDatabaseNameNeverStarts() async throws {
        let script = try ImportScriptFile("DROP TABLE t;")
        defer { script.remove() }
        let (session, _) = productionSession()
        var runs = 0

        await #expect(throws: DriverError.self) {
            try await ImportSQLSheet.runApprovedClient(
                reading: script.url, on: session, presenter: ScriptedPrompter(typed: "shop2", log: Log())
            ) { runs += 1 }
        }
        #expect(runs == 0)
    }

    @MainActor
    @Test func clientRunOnProductionWithNoPrompterNeverStarts() async throws {
        let script = try ImportScriptFile("DROP TABLE t;")
        defer { script.remove() }
        let (session, _) = productionSession()
        var runs = 0

        await #expect(throws: DriverError.self) {
            try await ImportSQLSheet.runApprovedClient(reading: script.url, on: session, presenter: nil) { runs += 1 }
        }
        #expect(runs == 0)
    }

    @MainActor
    @Test func clientRunOffProductionAsksNothing() async throws {
        let script = try ImportScriptFile("DROP TABLE t;")
        defer { script.remove() }
        let (session, _) = productionSession(isProduction: false)
        let log = Log()
        var runs = 0

        try await ImportSQLSheet.runApprovedClient(
            reading: script.url, on: session, presenter: ScriptedPrompter(typed: nil, log: log)
        ) { runs += 1 }

        #expect(runs == 1)
        #expect(log.all.isEmpty)
    }
}
