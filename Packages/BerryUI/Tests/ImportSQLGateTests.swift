@testable import BerryCore
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing
@testable import BerryUI

/// Import SQL through a command-line client. The client reads the file and
/// sends the statements itself, so none passes through `QueryService`: the
/// run is approved as a whole before the process exists.
@Suite("Import SQL through a client tool")
struct ImportSQLGateTests {
    private func importScript(
        _ script: URL, into session: Session, executable: CLIExecutable = .psql,
        options: ImportSQLOptions = ImportSQLOptions(stopOnError: true),
        presenter: (any WritePrompter)?, launcher: RecordingToolLauncher,
        onChecked: @MainActor @Sendable () -> Void = {}
    ) async throws {
        let client = executable == .mysql ? ExternalToolFixture.mysql : ExternalToolFixture.psql
        try await ImportSQLSheet.runCLIImport(
            fileURL: script, into: session, executable: executable, exeURL: client, options: options,
            presenter: presenter, launcher: launcher, onChecked: onChecked
        )
    }

    // MARK: Production

    @Test func cliImportOnProductionRequiresTypedDatabaseName() async throws {
        let script = try ExternalToolFixture.temporaryScript("INSERT INTO t VALUES (1);\n")
        defer { try? FileManager.default.removeItem(at: script) }
        let session = ExternalToolFixture.session(driver: .postgres, isProduction: true)

        let typed = RecordingToolPrompter(.approved(typed: "shop"))
        let witness = PasswordFileWitness()
        let started = RecordingToolLauncher { command in
            witness.look(command)
            return ExternalToolOutput(terminationStatus: 0)
        }
        try await importScript(script, into: session, presenter: typed, launcher: started)

        #expect(typed.prompts.map(\.level) == [
            .typedConfirm(objectName: "shop", reason: .externalToolOnProduction(tool: "psql", destructive: false)),
        ])
        #expect(typed.prompts.first?.externalTool?.flags == ["ON_ERROR_STOP=1"])
        #expect(typed.prompts.first?.scriptName == script.lastPathComponent)
        #expect(started.commands.count == 1)
        let command = try #require(started.commands.first)
        #expect(command.executableURL == ExternalToolFixture.psql)
        #expect(command.arguments.contains("ON_ERROR_STOP=1"))
        #expect(command.arguments.suffix(2) == ["-f", "-"])
        #expect(command.standardInput == script && command.editedInput == nil)
        // The password is in a file only the user can read, which is there
        // while psql runs and gone once it has exited.
        #expect(!(Array(command.environment.values) + command.arguments).contains { $0.contains(ExternalToolFixture.password) })
        let passwordFile = try #require(command.passwordFilePath)
        #expect(witness.sightings == [PasswordFileWitness.Sighting(
            text: "db.example:5432:*:app:\(ExternalToolFixture.password)\n", permissions: 0o600, directoryPermissions: 0o700
        )])
        #expect(!FileManager.default.fileExists(atPath: passwordFile))

        for refusal in [WritePromptAnswer.approved(typed: "shop2"), .approved(typed: nil), .declined] {
            let launcher = RecordingToolLauncher()
            await #expect(throws: DriverError.self) {
                try await importScript(script, into: session, presenter: RecordingToolPrompter(refusal), launcher: launcher)
            }
            #expect(launcher.commands.isEmpty, "\(refusal)")
        }

        let unasked = RecordingToolLauncher()
        await #expect(throws: DriverError.self) {
            try await importScript(script, into: session, presenter: nil, launcher: unasked)
        }
        #expect(unasked.commands.isEmpty)
    }

    /// The client reads the file itself, so what the app would refuse is
    /// refused before it starts.
    @Test func aBackupThatIsNotWholeStartsNoClient() async throws {
        let script = try ExternalToolFixture.temporaryScript(
            "-- BerryDB backup; format=2; engine=postgres; server=16; consistency=none\nINSERT INTO t VALUES (1);\n"
        )
        defer { try? FileManager.default.removeItem(at: script) }
        let launcher = RecordingToolLauncher()
        await #expect(throws: BackupFileError.incomplete) {
            try await importScript(
                script, into: ExternalToolFixture.session(driver: .postgres, isProduction: false), presenter: nil, launcher: launcher
            )
        }
        #expect(launcher.commands.isEmpty)
        #expect(ImportSQLSheet.cliFailureMessage(BackupFileError.incomplete, bundle: try ExternalToolFixture.english())
            .hasSuffix("Nothing was run."))
    }

    /// A file is read to its end before the question, so one that cannot be
    /// read is reported and nothing is asked.
    @Test func unreadableFileIsReportedBeforeAsking() async throws {
        let missing = URL(fileURLWithPath: NSTemporaryDirectory() + "berrydb-missing-\(UUID().uuidString).sql")
        let session = ExternalToolFixture.session(driver: .postgres, isProduction: true)
        let declined = RecordingToolPrompter(.declined)
        let launcher = RecordingToolLauncher()

        await #expect(throws: CocoaError.self) {
            try await importScript(missing, into: session, presenter: declined, launcher: launcher)
        }

        #expect(declined.prompts.isEmpty && launcher.commands.isEmpty)
    }

    /// mysql is asked for its version to pick its TLS options. That run
    /// comes after the approval too, so a refused import starts nothing.
    @Test func cancelledGateNeverLaunchesProcess() async throws {
        let script = try ExternalToolFixture.url("mysqldump-8.4.13.sql")
        let session = ExternalToolFixture.session(driver: .mysql, isProduction: true)
        let refused = RecordingToolLauncher()

        await #expect(throws: DriverError.self) {
            try await importScript(
                script, into: session, executable: .mysql, presenter: RecordingToolPrompter(.declined), launcher: refused
            )
        }
        #expect(refused.commands.isEmpty)

        let witness = PasswordFileWitness()
        let approved = RecordingToolLauncher { command in
            witness.look(command)
            return command.arguments == ["--no-defaults", "--version"]
                ? ExternalToolOutput(terminationStatus: 0, standardOutput: Data("mysql  Ver 8.4.13 for macos15 on arm64".utf8))
                : ExternalToolOutput(terminationStatus: 0)
        }
        try await importScript(
            script, into: session, executable: .mysql, presenter: RecordingToolPrompter(.approved(typed: "shop")),
            launcher: approved
        )
        #expect(approved.commands.count == 2)
        let version = try #require(approved.commands.first)
        #expect(version.arguments == ["--no-defaults", "--version"])
        #expect(version.environment["MYSQL_PWD"] == nil)
        #expect(version.passwordFilePath == nil)
        let run = try #require(approved.commands.last)
        #expect(run.arguments.contains("--database=shop"))
        #expect(run.arguments.contains("--ssl-mode=DISABLED"))
        #expect(run.standardInput == script)
        // The password is in the option file named first, which is there
        // while mysql runs and gone once it has exited.
        #expect(!(Array(run.environment.values) + run.arguments).contains { $0.contains(ExternalToolFixture.password) })
        let passwordFile = try #require(run.passwordFilePath)
        #expect(witness.sightings == [PasswordFileWitness.Sighting(
            text: "[client]\npassword=\"\(ExternalToolFixture.password)\"\n", permissions: 0o600, directoryPermissions: 0o700
        )])
        #expect(!FileManager.default.fileExists(atPath: passwordFile))
    }

    /// The password file does not outlive a run that ends badly: a tool
    /// that cannot be started, a run that is cancelled, and a tool that
    /// exits with an error.
    @Test(arguments: [CLIExecutable.psql, .mysql])
    func passwordFileIsRemovedWhenTheRunFails(executable: CLIExecutable) async throws {
        struct NotStarted: Error {}
        let script = try ExternalToolFixture.temporaryScript("INSERT INTO t VALUES (1);\n")
        defer { try? FileManager.default.removeItem(at: script) }
        let session = ExternalToolFixture.session(driver: executable == .mysql ? .mysql : .postgres, isProduction: false)
        let version = ExternalToolOutput(terminationStatus: 0, standardOutput: Data("mysql  Ver 8.4.13 for macos15 on arm64".utf8))

        let witness = PasswordFileWitness()
        let unstartable = RecordingToolLauncher { command in
            if command.arguments.last == "--version" { return version }
            witness.look(command)
            throw NotStarted()
        }
        await #expect(throws: NotStarted.self) {
            try await importScript(script, into: session, executable: executable, presenter: RecordingToolPrompter(.approved(typed: nil)), launcher: unstartable)
        }
        let cancelled = RecordingToolLauncher { command in
            if command.arguments.last == "--version" { return version }
            witness.look(command)
            throw CancellationError()
        }
        await #expect(throws: CancellationError.self) {
            try await importScript(script, into: session, executable: executable, presenter: RecordingToolPrompter(.approved(typed: nil)), launcher: cancelled)
        }
        let failing = RecordingToolLauncher { command in
            if command.arguments.last == "--version" { return version }
            witness.look(command)
            return ExternalToolOutput(terminationStatus: 1, standardError: Data("ERROR 1045 (28000): Access denied".utf8))
        }
        await #expect(throws: NSError.self) {
            try await importScript(script, into: session, executable: executable, presenter: RecordingToolPrompter(.approved(typed: nil)), launcher: failing)
        }

        #expect(witness.sightings.count == 3)
        for launcher in [unstartable, cancelled, failing] {
            let path = try #require(launcher.commands.last?.passwordFilePath)
            #expect(!FileManager.default.fileExists(atPath: path))
        }
    }

    /// A password the file cannot hold stops the run before any tool is
    /// started, and the sheet says why in its own language.
    @Test func unsupportedPasswordIsRefusedInTheSheetsLanguage() async throws {
        let script = try ExternalToolFixture.temporaryScript("INSERT INTO t VALUES (1);\n")
        defer { try? FileManager.default.removeItem(at: script) }
        let password = "two\nlines"
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(
                driver: .postgres, name: "Shop", host: "db.example", port: 5432,
                username: "app", password: password, database: "shop", tlsMode: .disable
            ),
            connection: RecordedConnection(matching: .contains), capabilities: Capabilities(),
            dialect: TestSQLDialect(), driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        let launcher = RecordingToolLauncher()
        var thrown: (any Error)?
        do {
            try await importScript(script, into: session, presenter: RecordingToolPrompter(.approved(typed: nil)), launcher: launcher)
        } catch {
            thrown = error
        }
        #expect(launcher.commands.isEmpty)
        let error = try #require(thrown as? ClientPasswordFileError)
        #expect(error == .unsupportedCharacter(.psql))

        let path = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj"))
        let vi = try #require(Bundle(path: path))
        let failures: [(ClientPasswordFileError, String?)] = [
            (.unsupportedCharacter(.psql), "psql"),
            (.unsupportedCharacter(.pg_restore), "pg_restore"),
            (.passwordTooLong(.mysql), "mysql"),
            (.directoryNotPrivate, nil),
        ]
        for (failure, name) in failures {
            let english = try ImportSQLSheet.cliFailureMessage(failure, bundle: ExternalToolFixture.english())
            #expect(english == failure.localizedDescription)
            let translated = ImportSQLSheet.cliFailureMessage(failure, bundle: vi)
            #expect(translated != english, "vi.lproj has no entry for \(failure)")
            if let name { #expect(translated.contains(name)) }
            #expect(RestoreDumpSheet.failureMessage(failure, bundle: vi) == translated)
            #expect(!translated.contains(password) && !english.contains(password))
        }
    }

    // MARK: Estimate

    /// The file has `DROP TABLE IF EXISTS` for each of three tables and
    /// `/*!50003 DROP PROCEDURE IF EXISTS … */` for a routine, which MySQL
    /// runs. Its rows hold `DROP TABLE customers;`, `TRUNCATE TABLE
    /// orders;` and `DELETE FROM audit_log;` as text, between `\'` and `\\`
    /// escapes, and the routine's body holds a DELETE that only runs when
    /// the routine is called.
    @Test func mysqldumpPrescanCountsDrops() async throws {
        let script = try ExternalToolFixture.url("mysqldump-8.4.13.sql")
        let text = try ExternalToolFixture.text("mysqldump-8.4.13.sql")
        #expect(text.contains("/*!40101 SET") && text.contains(#"'O\'Brien'"#) && text.contains(#"backslash \\'"#))

        let estimate = await SQLScriptPrescan.estimate(of: script, driver: .mysql)
        #expect(estimate.isComplete)
        #expect(estimate.scannedBytes == Int64(text.utf8.count))
        #expect(estimate.drops == 4)
        #expect(estimate.truncates == 0)
        #expect(estimate.deletes == 0)
        #expect(estimate.isDestructive)

        let session = ExternalToolFixture.session(driver: .mysql, isProduction: true)
        let declined = RecordingToolPrompter(.declined)
        await #expect(throws: DriverError.self) {
            try await importScript(
                script, into: session, executable: .mysql, presenter: declined, launcher: RecordingToolLauncher()
            )
        }
        let prompt = try #require(declined.prompts.first)
        #expect(prompt.level == .typedConfirm(
            objectName: "shop", reason: .externalToolOnProduction(tool: "mysql", destructive: true)
        ))
        #expect(prompt.externalTool?.destructive == true)
        #expect(try WriteEstimateText.lines(for: prompt, bundle: ExternalToolFixture.english()) == [
            "Run by mysql",
            "mysql is a separate program. It reads the file and runs all of it, without BerryDB asking about single statements.",
            "Found in the file: 4 × DROP",
        ])
    }

    /// The file drops two indexes, a view, three tables and two functions,
    /// and four constraints with `ALTER TABLE … DROP CONSTRAINT`. The body
    /// of a function, between `$$`, holds a DELETE, a DROP and a TRUNCATE
    /// that only run when it is called, and the rows after `COPY … FROM
    /// stdin` hold statements as text and one value that is `\.`.
    @Test func pgDumpScriptPrescanReadsDollarQuotes() async throws {
        let script = try ExternalToolFixture.url("pg_dump-16.16-clean.sql")
        let text = try ExternalToolFixture.text("pg_dump-16.16-clean.sql")
        #expect(text.contains("AS $$\nBEGIN\n  DELETE FROM audit_log;"))
        #expect(text.contains("FROM stdin;") && text.contains("\\restrict "))

        let estimate = await SQLScriptPrescan.estimate(of: script, driver: .postgres)
        #expect(estimate.isComplete)
        #expect(estimate.drops == 8)
        #expect(estimate.dataLossChanges == 4)
        #expect(estimate.truncates == 0)
        #expect(estimate.deletes == 0)

        let prompt = try await productionPrompt(for: script, driver: .postgres)
        #expect(try WriteEstimateText.lines(for: prompt, bundle: ExternalToolFixture.english()) == [
            "Run by psql with ON_ERROR_STOP=1",
            "psql is a separate program. It reads the file and runs all of it, without BerryDB asking about single statements.",
            "Found in the file: 8 × DROP, 4 × column or constraint drop",
        ])
    }

    /// A read that stops at the byte limit says so, and counts only the
    /// statements that ended before it.
    @Test func prescanStopsAtTheByteLimit() async throws {
        let script = try ExternalToolFixture.url("mysqldump-8.4.13.sql")
        let size = try ExternalToolFixture.text("mysqldump-8.4.13.sql").utf8.count

        let partial = await SQLScriptPrescan.estimate(of: script, driver: .mysql, byteLimit: 2_000, chunkSize: 512)
        #expect(!partial.isComplete)
        #expect(partial.scannedBytes == 2_000)
        #expect(partial.drops == 2)

        let whole = await SQLScriptPrescan.estimate(of: script, driver: .mysql, byteLimit: size, chunkSize: 512)
        #expect(whole.isComplete)
        #expect(whole.drops == 4)

        var prompt = try await productionPrompt(for: script, driver: .mysql, executable: .mysql)
        prompt.estimate = .script(partial)
        // The size is written as the system formats it, "2 KB" in English.
        let line = try #require(try WriteEstimateText.lines(for: prompt, bundle: ExternalToolFixture.english()).last)
        #expect(line.hasPrefix("Estimate from the first 2") && line.hasSuffix("of the file: 2 × DROP"))
    }

    /// A meta-command a client would act on does not end the count, and is
    /// counted as a statement that could not be recognised.
    @Test func prescanCountsPsqlMetaCommandsAsUnrecognized() async throws {
        let script = try ExternalToolFixture.temporaryScript("\\connect other\nDROP TABLE t;\n\\i more.sql\nSELECT 1;\n")
        defer { try? FileManager.default.removeItem(at: script) }

        let estimate = await SQLScriptPrescan.estimate(of: script, driver: .postgres)

        #expect(estimate.isComplete)
        #expect(estimate.statementCount == 4)
        #expect(estimate.drops == 1)
        #expect(estimate.count(of: .unknown) >= 2)
    }

    /// The file is read in chunks, so the rows after `COPY … FROM stdin`,
    /// the line that ends them and a meta-command line can each be cut in
    /// two. The count is the same wherever the cuts fall.
    @Test func prescanCountIsTheSameForEveryChunkSize() async throws {
        let dump = try ExternalToolFixture.url("pg_dump-16.16-clean.sql")
        let commands = try ExternalToolFixture.temporaryScript(
            "\\connect other\r\nCOPY t (a) FROM stdin;\r\n1\r\n\\.\r\nDROP TABLE t;\n\\i more.sql\nSELECT 1;\n"
        )
        defer { try? FileManager.default.removeItem(at: commands) }

        for script in [dump, commands] {
            let whole = await SQLScriptPrescan.estimate(of: script, driver: .postgres)
            #expect(whole.isComplete && whole.drops > 0)
            for chunkSize in [1, 7, 61] {
                let cut = await SQLScriptPrescan.estimate(of: script, driver: .postgres, chunkSize: chunkSize)
                #expect(cut == whole, "\(script.lastPathComponent) in chunks of \(chunkSize)")
            }
        }
    }

    private func productionPrompt(
        for script: URL, driver: DriverID, executable: CLIExecutable = .psql
    ) async throws -> WritePrompt {
        let declined = RecordingToolPrompter(.declined)
        await #expect(throws: DriverError.self) {
            try await importScript(
                script, into: ExternalToolFixture.session(driver: driver, isProduction: true), executable: executable,
                presenter: declined, launcher: RecordingToolLauncher()
            )
        }
        return try #require(declined.prompts.first)
    }

    // MARK: Off production

    /// The person chose never to be asked, and the program does with the
    /// checked file what an import in this process does.
    @Test func aConnectionThatNeverAsksImportsACheckedFileWithoutAQuestion() async throws {
        let session = ExternalToolFixture.session(driver: .postgres, isProduction: false, confirmation: .never)
        let prompter = RecordingToolPrompter(.approved(typed: nil))
        let launcher = RecordingToolLauncher()
        let script = try ExternalToolFixture.temporaryScript("\\echo start\nDROP TABLE t;\nDELETE FROM u;\n")
        defer { try? FileManager.default.removeItem(at: script) }
        try await importScript(script, into: session, presenter: prompter, launcher: launcher)
        #expect(prompter.prompts.isEmpty && launcher.commands.count == 1)

        let account = try ExternalToolFixture.temporaryScript("SELECT 1;\nDROP ROLE ann;\n")
        defer { try? FileManager.default.removeItem(at: account) }
        let declined = RecordingToolPrompter(.declined)
        await #expect(throws: DriverError.self) {
            try await importScript(account, into: session, presenter: declined, launcher: launcher)
        }
        #expect(declined.prompts.map(\.level) == [.typedConfirm(objectName: "shop", reason: .dropAccount)])
        #expect(launcher.commands.count == 1)

        // A command of the program ends the import there too.
        let command = try ExternalToolFixture.temporaryScript("SELECT 1;\n\\! ls\n")
        defer { try? FileManager.default.removeItem(at: command) }
        await #expect(throws: ExternalToolError.clientCommand("\\!", of: .psql, line: 2)) {
            try await importScript(command, into: session, presenter: prompter, launcher: launcher)
        }
        #expect(prompter.prompts.isEmpty && launcher.commands.count == 1)
    }

    /// A client tool run asks what its statements would ask in an import in
    /// this process, such as a DELETE without WHERE. The soft deletion
    /// confirms are not asked for a script, and the question is then about
    /// the program.
    @Test func offProductionAsksOnce() async throws {
        let session = ExternalToolFixture.session(driver: .postgres, isProduction: false)

        let drop = try ExternalToolFixture.temporaryScript("DROP TABLE t;\nDELETE FROM u WHERE id = 1;\n")
        defer { try? FileManager.default.removeItem(at: drop) }
        let asked = RecordingToolPrompter(.approved(typed: nil))
        let started = RecordingToolLauncher()
        try await importScript(drop, into: session, presenter: asked, launcher: started)
        let psql = DangerLevel.confirm(.externalTool(tool: "psql", destructive: true))
        #expect(asked.prompts.map(\.level) == [psql])
        #expect(started.commands.count == 1)

        // A `pg_dump --clean` script drops constraints as well as tables,
        // and a constraint drop is a soft deletion confirm too.
        let dump = try ExternalToolFixture.url("pg_dump-16.16-clean.sql")
        let restored = RecordingToolLauncher()
        try await importScript(dump, into: session, presenter: asked, launcher: restored)
        #expect(asked.prompts.map(\.level) == [psql, psql])
        // The restrict and unrestrict lines of pg_dump are left out.
        #expect(restored.commands.map { $0.editedInput?.script.edits.map(\.command) } == [[nil, nil]])

        let delete = try ExternalToolFixture.temporaryScript("INSERT INTO t VALUES (1);\nDELETE FROM t;\n")
        defer { try? FileManager.default.removeItem(at: delete) }
        let declined = RecordingToolPrompter(.declined)
        let refused = RecordingToolLauncher()
        await #expect(throws: DriverError.self) {
            try await importScript(delete, into: session, presenter: declined, launcher: refused)
        }
        #expect(declined.prompts.map(\.level) == [.confirm(.deleteWithoutWhere)])
        #expect(refused.commands.isEmpty)

        let accepted = RecordingToolLauncher()
        try await importScript(
            delete, into: session, presenter: RecordingToolPrompter(.approved(typed: nil)), launcher: accepted
        )
        #expect(accepted.commands.count == 1)
    }

    // MARK: Launch

    /// The process is started only against the gate's approval of that run
    /// on that session, and that approval covers no statement.
    @Test func onlyTheApprovalOfTheRunStartsTheTool() async throws {
        let script = try ExternalToolFixture.temporaryScript("DROP TABLE t;\n")
        defer { try? FileManager.default.removeItem(at: script) }
        let session = ExternalToolFixture.session(driver: .postgres, isProduction: true)
        let target = WriteTarget(session: session)
        let policy = QueryService.policy(for: session)
        let typed = RecordingToolPrompter(.approved(typed: "shop"))
        let plan = ExternalToolPlan(executable: .psql, executableURL: ExternalToolFixture.psql, fileURL: script)
        let run = ExternalToolRun(plan: plan, estimate: nil)
        let command = ExternalToolCommand(
            executableURL: plan.executableURL, arguments: ["-w", "-X", "-v", "ON_ERROR_STOP=1"], environment: [:],
            standardInput: nil, capturesStandardOutput: false
        )
        let launcher = RecordingToolLauncher()

        let forScript = try #require(await ProtectionGate.authorize(
            .sqlStream(name: script.lastPathComponent, byteCount: nil, target: target), policy: policy, presenter: typed
        ))
        let forStatements = try #require(await ProtectionGate.authorize(
            .sqlStatements(["DROP TABLE t"], target: target), policy: policy,
            presenter: RecordingToolPrompter(.approved(typed: "t"))
        ))
        let other = ExternalToolFixture.session(driver: .postgres, isProduction: true)
        let forOtherSession = try #require(await ProtectionGate.authorize(
            .externalTool(run, target: WriteTarget(session: other)), policy: policy, presenter: typed
        ))
        let otherRun = ExternalToolRun(
            plan: ExternalToolPlan(executable: .psql, executableURL: plan.executableURL, fileURL: script, scriptOptions: .init(stopOnError: false)),
            estimate: nil
        )
        let forOtherRun = try #require(await ProtectionGate.authorize(
            .externalTool(otherRun, target: target), policy: policy, presenter: typed
        ))
        for authorization in [forScript, forStatements, forOtherSession, forOtherRun] {
            await #expect(throws: DriverError.self) {
                try await ExternalToolGate.start(
                    command, for: run, on: session, authorization: authorization, launcher: launcher
                )
            }
        }
        #expect(launcher.commands.isEmpty)

        let approved = try #require(await ProtectionGate.authorize(
            .externalTool(run, target: target), policy: policy, presenter: typed
        ))
        let drop = DangerGuard.classify("DROP TABLE t", driver: .postgres)
        #expect(!approved.covers("DROP TABLE t", operations: drop, sessionID: session.id, policy: policy))

        _ = try await ExternalToolGate.start(
            command, for: run, on: session, authorization: approved, launcher: launcher
        )
        #expect(launcher.commands == [command])

        approved.finish()
        await #expect(throws: DriverError.self) {
            try await ExternalToolGate.start(
                command, for: run, on: session, authorization: approved, launcher: launcher
            )
        }
        #expect(launcher.commands == [command])
    }

    /// The flags a run was approved with are the flags the process gets.
    @Test func toolIsNotStartedWithFlagsOtherThanTheApprovedOnes() async throws {
        let script = try ExternalToolFixture.temporaryScript("SELECT 1;\n")
        defer { try? FileManager.default.removeItem(at: script) }
        let session = ExternalToolFixture.session(driver: .postgres, isProduction: true)
        let launcher = RecordingToolLauncher()
        let plan = ExternalToolPlan(executable: .psql, executableURL: ExternalToolFixture.psql, fileURL: script)

        await #expect(throws: ExternalToolError.flagsDiffer(
            approved: ["ON_ERROR_STOP=1"], built: ["ON_ERROR_STOP=1", "--single-transaction"]
        )) {
            _ = try await ImportSQLSheet.runApprovedClient(
                plan, on: session, presenter: RecordingToolPrompter(.approved(typed: "shop")), launcher: launcher
            ) { _, _ in
                try session.cliInvocation(
                    for: .psql, fileURL: script, mysqlClient: nil, inheritedEnvironment: [:],
                    scriptOptions: CLIScriptOptions(stopOnError: true, singleTransaction: true)
                )
            }
        }
        #expect(launcher.commands.isEmpty)
    }

    /// The connection becomes stricter while the question is on the screen.
    @Test(arguments: [
        ConnectionProtection(isReadOnly: true), ConnectionProtection(label: .production), ConnectionProtection(confirmation: .everyWrite),
    ])
    func toolIsNotStartedOnceTheConnectionIsStricter(saved: ConnectionProtection) async throws {
        struct Presenter: WritePrompter {
            let session: Session
            let saved: ConnectionProtection
            func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
                session.tightenProtection(by: saved)
                return .approved(typed: prompt.expectedTypedName)
            }
        }
        let script = try ExternalToolFixture.temporaryScript("UPDATE t SET a = 1;\n")
        defer { try? FileManager.default.removeItem(at: script) }
        let session = ExternalToolFixture.session(driver: .postgres, isProduction: false)
        let launcher = RecordingToolLauncher()
        let plan = ExternalToolPlan(executable: .psql, executableURL: ExternalToolFixture.psql, fileURL: script)

        let run = try await ExternalToolGate.approve(plan, on: session, presenter: Presenter(session: session, saved: saved), launcher: launcher)
        let invocation = try session.cliInvocation(for: .psql, fileURL: script, mysqlClient: nil, inheritedEnvironment: [:])
        do {
            _ = try await run.launch(invocation)
            Issue.record("the tool was started")
        } catch DriverError.refusedReadOnly(.file) {
            #expect(saved.isReadOnly)
        } catch ExternalToolError.strictnessRaised {
            #expect(!saved.isReadOnly)
        }
        #expect(launcher.commands.isEmpty)
    }

    /// The file a run was approved for is the file pg_restore is given.
    @Test func toolIsNotStartedOnAFileOtherThanTheApprovedOne() async throws {
        let script = try ExternalToolFixture.temporaryScript("SELECT 1;\n")
        let other = try ExternalToolFixture.temporaryScript("DROP TABLE t;\n")
        defer {
            try? FileManager.default.removeItem(at: script)
            try? FileManager.default.removeItem(at: other)
        }
        let session = ExternalToolFixture.session(driver: .postgres, isProduction: true)
        let launcher = RecordingToolLauncher()
        let plan = ExternalToolPlan(executable: .pg_restore, executableURL: ExternalToolFixture.pgRestore, fileURL: script)

        await #expect(throws: ExternalToolError.fileDiffers(approved: script.lastPathComponent)) {
            _ = try await ImportSQLSheet.runApprovedClient(
                plan, on: session, presenter: RecordingToolPrompter(.approved(typed: "shop")), launcher: launcher
            ) { _, _ in
                try session.cliInvocation(for: .pg_restore, fileURL: other, mysqlClient: nil, inheritedEnvironment: [:])
            }
        }
        #expect(launcher.commands.allSatisfy { $0.arguments.first == "--list" })
    }

    /// The sheet says "Checking the file…" until the question.
    @MainActor
    @Test func theQuestionComesOnceTheFileIsChecked() async throws {
        @MainActor
        final class Steps {
            var names: [String] = []
        }
        struct Presenter: WritePrompter {
            let steps: Steps
            func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
                await MainActor.run { steps.names.append("asked") }
                return .approved(typed: "shop")
            }
        }
        let script = try ExternalToolFixture.temporaryScript("SELECT 1;\n")
        defer { try? FileManager.default.removeItem(at: script) }
        let steps = Steps()
        let session = ExternalToolFixture.session(driver: .postgres, isProduction: true)
        try await importScript(
            script, into: session, presenter: Presenter(steps: steps), launcher: RecordingToolLauncher()
        ) { steps.names.append("checked") }
        #expect(steps.names == ["checked", "asked"])
    }

    /// A file that is still being checked has changed nothing.
    @Test func anImportCancelledDuringTheCheckAsksAndStartsNothing() async throws {
        let script = try ExternalToolFixture.temporaryScript("SELECT 1;\n")
        defer { try? FileManager.default.removeItem(at: script) }
        let session = ExternalToolFixture.session(driver: .postgres, isProduction: true)
        let prompter = RecordingToolPrompter(.approved(typed: "shop"))
        let launcher = RecordingToolLauncher()
        let run = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await importScript(script, into: session, presenter: prompter, launcher: launcher)
        }
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(prompter.prompts.isEmpty && launcher.commands.isEmpty)
    }

    /// The positions of the lines psql gets in another form are those of the
    /// file as it was read.
    @Test func aFileChangedDuringTheQuestionIsNotRun() async throws {
        struct Presenter: WritePrompter {
            let script: URL
            func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
                try? "\\connect other\nSELECT 1;\n".write(to: script, atomically: true, encoding: .utf8)
                return .approved(typed: nil)
            }
        }
        let script = try ExternalToolFixture.temporaryScript("SELECT 1;\n")
        defer { try? FileManager.default.removeItem(at: script) }
        let session = ExternalToolFixture.session(driver: .postgres, isProduction: false)
        let launcher = RecordingToolLauncher()
        await #expect(throws: ExternalToolError.scriptChanged) {
            try await importScript(script, into: session, presenter: Presenter(script: script), launcher: launcher)
        }
        #expect(launcher.commands.isEmpty)
    }

    /// A command of the program ends the import before the question, wherever
    /// it stands, and the sheet names it.
    @Test(arguments: [
        (CLIExecutable.psql, DriverID.postgres, "SELECT 1;\nSELECT 2 \\g out.txt\n", "\\g"),
        (.mysql, .mysql, "SELECT 1;\nsource more.sql\n", "source"),
        (.sqlite3, .sqlite, "SELECT 1;\n.once out.txt\n", ".once"),
    ])
    func aCommandOfTheProgramStartsNothing(tool: CLIExecutable, driver: DriverID, text: String, command: String) async throws {
        let script = try ExternalToolFixture.temporaryScript(text)
        defer { try? FileManager.default.removeItem(at: script) }
        let prompter = RecordingToolPrompter(.approved(typed: "shop"))
        let launcher = RecordingToolLauncher()
        let refusal = ExternalToolError.clientCommand(command, of: tool, line: 2)
        await #expect(throws: refusal) {
            try await importScript(
                script, into: ExternalToolFixture.session(driver: driver, isProduction: true), executable: tool,
                presenter: prompter, launcher: launcher
            )
        }
        #expect(prompter.prompts.isEmpty && launcher.commands.isEmpty)
        #expect(try ImportSQLSheet.cliFailureMessage(refusal, bundle: table("en")) == refusal.localizedDescription)
        let vietnamese = try ImportSQLSheet.cliFailureMessage(refusal, bundle: table("vi"))
        #expect(vietnamese.hasPrefix("Dòng 2: \(command) ") && vietnamese.contains(tool.binaryName))
    }

    /// The sheet names the switch that imports without the program.
    @Test func aStatementThatSqlite3DoesNotRunStartsNothing() async throws {
        let script = try ExternalToolFixture.temporaryScript("CREATE TABLE t (a);\nVACUUM;\n")
        defer { try? FileManager.default.removeItem(at: script) }
        let prompter = RecordingToolPrompter(.approved(typed: nil))
        let launcher = RecordingToolLauncher()
        let refusal = ExternalToolError.clientStatement("VACUUM", of: .sqlite3, line: 2)
        await #expect(throws: refusal) {
            try await importScript(
                script, into: ExternalToolFixture.session(driver: .sqlite, isProduction: false), executable: .sqlite3,
                presenter: prompter, launcher: launcher
            )
        }
        #expect(prompter.prompts.isEmpty && launcher.commands.isEmpty)
        let english = try ImportSQLSheet.cliFailureMessage(refusal, bundle: table("en"))
        #expect(english.hasPrefix("Line 2: sqlite3 does not run VACUUM here.") && english.contains("\"Import with sqlite3\""))
        let vietnamese = try ImportSQLSheet.cliFailureMessage(refusal, bundle: table("vi"))
        #expect(vietnamese.hasPrefix("Dòng 2: sqlite3 ") && vietnamese.contains("VACUUM"))
    }

    @Test func refusalsOfTheRunAreTranslated() throws {
        for refusal in [ExternalToolError.scriptChanged, .psqlTooOld, .unendedUse(line: 3)] {
            #expect(try ImportSQLSheet.cliFailureMessage(refusal, bundle: table("en")) == refusal.localizedDescription)
            #expect(try ImportSQLSheet.cliFailureMessage(refusal, bundle: table("vi")) != refusal.localizedDescription)
        }
    }

    private static func answeringVersion() -> RecordingToolLauncher {
        RecordingToolLauncher { command in
            command.arguments.last == "--version"
                ? ExternalToolOutput(terminationStatus: 0, standardOutput: Data("mysql  Ver 8.4.13 for macos15 on arm64".utf8))
                : ExternalToolOutput(terminationStatus: 0)
        }
    }

    /// After a `USE` the connection is no longer in the saved database.
    @Test func mysqlStartsInTheDatabaseTheQuestionNames() async throws {
        /// The connection moves on while the question is on the screen.
        struct Presenter: WritePrompter {
            let connection: RecordedConnection
            let log: RecordingToolPrompter
            func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
                connection.announceDatabase("later")
                return await log.present(prompt)
            }
        }
        let script = try ExternalToolFixture.temporaryScript("DROP TABLE t;\n")
        defer { try? FileManager.default.removeItem(at: script) }
        let session = ExternalToolFixture.session(driver: .mysql, isProduction: true)
        let connection = try #require(session.connection as? RecordedConnection)
        connection.announceDatabase("archive")
        let log = RecordingToolPrompter(.approved(typed: "archive"))
        let launcher = Self.answeringVersion()

        try await importScript(
            script, into: session, executable: .mysql, presenter: Presenter(connection: connection, log: log), launcher: launcher
        )

        #expect(log.prompts.map(\.target.databaseName) == ["archive"])
        let run = try #require(launcher.commands.last)
        #expect(run.arguments.filter { $0.hasPrefix("--database") } == ["--database=archive"])
    }

    @Test func mysqlIsNotStartedInAnUnknownDatabase() async throws {
        let script = try ExternalToolFixture.temporaryScript("DROP TABLE t;\n")
        defer { try? FileManager.default.removeItem(at: script) }
        let session = ExternalToolFixture.session(driver: .mysql, isProduction: true)
        try #require(session.connection as? RecordedConnection).announceDatabase(nil)
        let prompter = RecordingToolPrompter(.approved(typed: "Shop"))
        let launcher = RecordingToolLauncher()

        await #expect(throws: ExternalToolError.databaseUnknown) {
            try await importScript(script, into: session, executable: .mysql, presenter: prompter, launcher: launcher)
        }

        #expect(prompter.prompts.isEmpty && launcher.commands.isEmpty)
        let english = try ImportSQLSheet.cliFailureMessage(ExternalToolError.databaseUnknown, bundle: ExternalToolFixture.english())
        #expect(english.contains("not known") && english.contains("Import with mysql"))
    }

    @Test func mysqlIsNotStartedInAnotherDatabaseThanTheApprovedOne() async throws {
        let script = try ExternalToolFixture.temporaryScript("SELECT 1;\n")
        defer { try? FileManager.default.removeItem(at: script) }
        let session = ExternalToolFixture.session(driver: .mysql, isProduction: false)
        try #require(session.connection as? RecordedConnection).announceDatabase("archive")
        let launcher = Self.answeringVersion()
        let plan = ExternalToolPlan(executable: .mysql, executableURL: ExternalToolFixture.mysql, fileURL: script)

        await #expect(throws: ExternalToolError.databaseDiffers) {
            _ = try await ImportSQLSheet.runApprovedClient(
                plan, on: session, presenter: RecordingToolPrompter(.approved(typed: nil)), launcher: launcher
            ) { client, _ in
                try session.cliInvocation(for: .mysql, fileURL: script, mysqlClient: client, inheritedEnvironment: [:])
            }
        }
        #expect(launcher.commands.allSatisfy { $0.arguments.last == "--version" })
    }

    /// mysql has no option for a single transaction. The import is refused
    /// before the question, not after the name is typed.
    @Test func unsupportedOptionIsRefusedBeforeAsking() async throws {
        let script = try ExternalToolFixture.temporaryScript("SELECT 1;\n")
        defer { try? FileManager.default.removeItem(at: script) }
        let session = ExternalToolFixture.session(driver: .mysql, isProduction: true)
        let prompter = RecordingToolPrompter(.approved(typed: "shop"))
        let launcher = RecordingToolLauncher()

        await #expect(throws: CLIScriptOptionError.singleTransactionUnsupported(.mysql)) {
            try await importScript(
                script, into: session, executable: .mysql,
                options: ImportSQLOptions(stopOnError: true, wrapInTransaction: true),
                presenter: prompter, launcher: launcher
            )
        }
        #expect(prompter.prompts.isEmpty)
        #expect(launcher.commands.isEmpty)
    }

    /// What the client printed still decides whether the import failed.
    @Test func clientFailureIsReported() async throws {
        let script = try ExternalToolFixture.temporaryScript("SELECT 1;\n")
        defer { try? FileManager.default.removeItem(at: script) }
        let session = ExternalToolFixture.session(driver: .postgres, isProduction: false)
        let failing = RecordingToolLauncher { _ in
            ExternalToolOutput(terminationStatus: 3, standardError: Data("psql:dump.sql:1: ERROR:  relation \"t\" does not exist\n".utf8))
        }

        do {
            try await importScript(script, into: session, presenter: RecordingToolPrompter(.approved(typed: nil)), launcher: failing)
            Issue.record("a client that exits 3 must fail the import")
        } catch {
            #expect(error.localizedDescription == "psql:dump.sql:1: ERROR:  relation \"t\" does not exist")
        }
    }

    /// A SQLite database is the one argument sqlite3 is given by position.
    @Test func sqliteDatabaseNameCannotBeReadAsAnOption() {
        let script = URL(fileURLWithPath: "/nonexistent/dump.sql")
        #expect(SQLCLIImporter.buildArguments(
            for: .sqlite3, fileURL: script, host: nil, port: nil, database: "-bail.db", user: nil
        ) == ["-bail", "-safe", "./-bail.db"])
        #expect(SQLCLIImporter.buildArguments(
            for: .sqlite3, fileURL: script, host: nil, port: nil, database: "/data/app.db", user: nil
        ) == ["-bail", "-safe", "/data/app.db"])
    }

    // MARK: The app's own launcher

    /// The launcher that runs a process, with the system's sqlite3: the
    /// script reaches the client on its standard input, and a statement
    /// that fails comes back as the import's error. A SQLite profile has no
    /// database name, so the connection's name is the one typed.
    @Test func sqlite3ImportRunsThroughTheProcessLauncher() async throws {
        let sqlite3 = URL(fileURLWithPath: "/usr/bin/sqlite3")
        try #require(FileManager.default.isExecutableFile(atPath: sqlite3.path))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("berrydb-sqlite3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("shop.db")
        let session = Session(
            id: UUID(), profileID: nil, isProduction: true,
            config: .sqlite(path: database.path, name: "Shop file"),
            connection: RecordedConnection(matching: .contains), capabilities: Capabilities(transactions: true),
            dialect: TestSQLDialect(), driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        let script = directory.appendingPathComponent("rows.sql")
        try "CREATE TABLE t(a);\nINSERT INTO t VALUES (1);\nINSERT INTO t VALUES (2);\n".write(to: script, atomically: true, encoding: .utf8)
        let typed = RecordingToolPrompter(.approved(typed: "Shop file"))

        try await ImportSQLSheet.runCLIImport(
            fileURL: script, into: session, executable: .sqlite3, exeURL: sqlite3,
            options: ImportSQLOptions(stopOnError: true), presenter: typed
        )

        #expect(typed.prompts.map(\.level) == [
            .typedConfirm(objectName: "Shop file", reason: .externalToolOnProduction(tool: "sqlite3", destructive: false)),
        ])
        let count = try await ProcessToolLauncher().run(ExternalToolCommand(
            executableURL: sqlite3, arguments: [database.path, "SELECT count(*), sum(a) FROM t;"],
            environment: [:], standardInput: nil, capturesStandardOutput: true
        ))
        #expect(String(decoding: count.standardOutput, as: UTF8.self) == "2|3\n")

        let failing = directory.appendingPathComponent("failing.sql")
        try "INSERT INTO t VALUES (3);\nINSERT INTO missing VALUES (1);\nINSERT INTO t VALUES (4);\n"
            .write(to: failing, atomically: true, encoding: .utf8)
        do {
            try await ImportSQLSheet.runCLIImport(
                fileURL: failing, into: session, executable: .sqlite3, exeURL: sqlite3,
                options: ImportSQLOptions(stopOnError: true), presenter: typed
            )
            Issue.record("a script with a failing statement must fail the import")
        } catch {
            #expect(error.localizedDescription.contains("no such table: missing"), "\(error.localizedDescription)")
        }
    }

    // MARK: Translations

    private static let translatedKeys = [
        "Run %@ on a PRODUCTION connection?",
        "Run %@ on a PRODUCTION connection? It drops or deletes existing data.",
        "Run by %@",
        "Run by %@ with %@",
        "%@ is a separate program. It reads the file and runs all of it, without BerryDB asking about single statements.",
        "Found in the file: %@",
        "No DROP, TRUNCATE or DELETE found in the file.",
        "No estimate: the file could not be read.",
        "Estimate from the first %@ of the file: %@",
        "Estimate from the first %@ of the file: no DROP, TRUNCATE or DELETE found.",
        "Archive: %lld table(s), %lld with data, %lld index(es)",
        "--clean will DROP %lld table(s) and the other archived objects before restoring them.",
        "No estimate: the archive could not be listed.",
    ]

    private func table(_ language: String) throws -> Bundle {
        let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
        return try #require(Bundle(path: path))
    }

    /// Every sentence the dialog adds has an entry in both tables, under
    /// the key the code builds, and the dialog's lines resolve against the
    /// Vietnamese one.
    @Test func dialogTextIsTranslatedForEveryShippedLanguage() async throws {
        let missing = "\u{0}missing"
        for key in Self.translatedKeys {
            #expect(try table("en").localizedString(forKey: key, value: missing, table: nil) == key)
            let vietnamese = try table("vi").localizedString(forKey: key, value: missing, table: nil)
            #expect(vietnamese != missing && vietnamese != key, "vi.lproj has no entry for \(key)")
        }

        let script = try ExternalToolFixture.url("pg_dump-16.16-clean.sql")
        let prompt = try await productionPrompt(for: script, driver: .postgres)
        #expect(try WriteEstimateText.lines(for: prompt, bundle: table("vi")) == [
            "Chạy bằng psql với ON_ERROR_STOP=1",
            "psql là một chương trình riêng. Chương trình này đọc file và chạy toàn bộ, BerryDB không hỏi về từng câu lệnh.",
            "Tìm thấy trong file: 8 × DROP, 4 × xóa cột hoặc ràng buộc",
        ])
        var archive = prompt
        archive.estimate = .archive(ArchiveEstimate(tables: 3, tablesWithData: 2, indexes: 1, dropsObjectsFirst: true))
        #expect(try WriteEstimateText.lines(for: archive, bundle: table("vi")).suffix(2) == [
            "Archive: 3 bảng, 2 bảng có dữ liệu, 1 index",
            "--clean sẽ DROP 3 bảng và các đối tượng khác trong archive trước khi khôi phục.",
        ])
    }

    // MARK: In-process import

    /// An import in this process is approved as a script, and its dialog
    /// carries the same count.
    @MainActor
    @Test func directImportOnProductionShowsTheEstimate() async throws {
        let script = try ExternalToolFixture.temporaryScript("INSERT INTO t VALUES (1);\nDROP TABLE t;\n")
        defer { try? FileManager.default.removeItem(at: script) }
        let session = ExternalToolFixture.session(driver: .postgres, isProduction: true)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let declined = RecordingToolPrompter(.declined)

        let result = await ImportSQLSheet.importDirectly(
            from: script, on: session, options: ImportSQLOptions(stopOnError: true), presenter: declined, report: { _ in }
        )

        #expect(!result.succeeded)
        let prompt = try #require(declined.prompts.first)
        #expect(prompt.externalTool == nil)
        guard case .script(let estimate)? = prompt.estimate else {
            Issue.record("expected the script's estimate, got \(String(describing: prompt.estimate))")
            return
        }
        #expect(estimate.drops == 1 && estimate.isComplete)
        #expect(try WriteEstimateText.lines(for: prompt, bundle: ExternalToolFixture.english()) == ["Found in the file: 1 × DROP"])
    }
}
