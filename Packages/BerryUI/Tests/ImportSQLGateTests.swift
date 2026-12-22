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
        presenter: (any WritePrompter)?, launcher: RecordingToolLauncher
    ) async throws {
        let client = executable == .mysql ? ExternalToolFixture.mysql : ExternalToolFixture.psql
        try await ImportSQLSheet.runCLIImport(
            fileURL: script, into: session, executable: executable, exeURL: client, options: options,
            presenter: presenter, launcher: launcher
        )
    }

    // MARK: Production

    @Test func cliImportOnProductionRequiresTypedDatabaseName() async throws {
        let script = try ExternalToolFixture.temporaryScript("INSERT INTO t VALUES (1);\n")
        defer { try? FileManager.default.removeItem(at: script) }
        let session = ExternalToolFixture.session(driver: .postgres, isProduction: true)

        let typed = RecordingToolPrompter(.approved(typed: "shop"))
        let started = RecordingToolLauncher()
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
        #expect(command.arguments.suffix(2) == ["-f", script.path(percentEncoded: false)])
        #expect(command.environment["PGPASSWORD"] == ExternalToolFixture.password)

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

    /// The estimate adds to the question and takes nothing from it: a file
    /// that cannot be read ahead is still approved by typing the name.
    @Test func unreadableFileStillAsksForTheDatabaseName() async throws {
        let missing = URL(fileURLWithPath: NSTemporaryDirectory() + "berrydb-missing-\(UUID().uuidString).sql")
        let session = ExternalToolFixture.session(driver: .postgres, isProduction: true)
        let declined = RecordingToolPrompter(.declined)
        let launcher = RecordingToolLauncher()

        await #expect(throws: DriverError.self) {
            try await importScript(missing, into: session, presenter: declined, launcher: launcher)
        }

        let prompt = try #require(declined.prompts.first)
        #expect(prompt.level == .typedConfirm(
            objectName: "shop", reason: .externalToolOnProduction(tool: "psql", destructive: false)
        ))
        #expect(prompt.estimate == .script(ScriptEstimate()))
        #expect(try WriteEstimateText.lines(for: prompt, bundle: ExternalToolFixture.english()) == [
            "Run by psql with ON_ERROR_STOP=1",
            "No estimate: the file could not be read.",
        ])
        #expect(launcher.commands.isEmpty)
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

        let approved = RecordingToolLauncher { command in
            command.arguments == ["--no-defaults", "--version"]
                ? ExternalToolOutput(terminationStatus: 0, standardOutput: Data("mysql  Ver 8.4.13 for macos15 on arm64".utf8))
                : ExternalToolOutput(terminationStatus: 0)
        }
        try await importScript(
            script, into: session, executable: .mysql, presenter: RecordingToolPrompter(.approved(typed: "shop")),
            launcher: approved
        )
        #expect(approved.commands.map(\.arguments.first) == ["--no-defaults", "--no-defaults"])
        let version = try #require(approved.commands.first)
        #expect(version.arguments == ["--no-defaults", "--version"])
        #expect(version.environment["MYSQL_PWD"] == nil)
        let run = try #require(approved.commands.last)
        #expect(run.arguments.contains("--database=shop"))
        #expect(run.arguments.contains("--ssl-mode=DISABLED"))
        #expect(run.standardInput == script)
        #expect(run.environment["MYSQL_PWD"] == ExternalToolFixture.password)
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

    /// A client tool run asks what its statements would ask in an import
    /// in this process: the soft deletion confirms are not asked for a
    /// script, and a DELETE without WHERE is.
    @Test func offProductionAsksWhatAnInProcessImportWould() async throws {
        let session = ExternalToolFixture.session(driver: .postgres, isProduction: false)

        let drop = try ExternalToolFixture.temporaryScript("DROP TABLE t;\nDELETE FROM u WHERE id = 1;\n")
        defer { try? FileManager.default.removeItem(at: drop) }
        let silent = RecordingToolPrompter(.declined)
        let started = RecordingToolLauncher()
        try await importScript(drop, into: session, presenter: silent, launcher: started)
        #expect(silent.prompts.isEmpty)
        #expect(started.commands.count == 1)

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
                    command, for: run, sessionID: session.id, authorization: authorization, launcher: launcher
                )
            }
        }
        #expect(launcher.commands.isEmpty)

        let approved = try #require(await ProtectionGate.authorize(
            .externalTool(run, target: target), policy: policy, presenter: typed
        ))
        let level = ProtectionGate.level(
            for: [DangerGuard.classify("DROP TABLE t", driver: .postgres)], policy: policy, target: target
        )
        #expect(!approved.covers("DROP TABLE t", sessionID: session.id, policy: policy, level: level))

        _ = try await ExternalToolGate.start(
            command, for: run, sessionID: session.id, authorization: approved, launcher: launcher
        )
        #expect(launcher.commands == [command])

        approved.finish()
        await #expect(throws: DriverError.self) {
            try await ExternalToolGate.start(
                command, for: run, sessionID: session.id, authorization: approved, launcher: launcher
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
            ) { _ in
                try session.cliInvocation(
                    for: .psql, fileURL: script, mysqlClient: nil, inheritedEnvironment: [:],
                    scriptOptions: CLIScriptOptions(stopOnError: true, singleTransaction: true)
                )
            }
        }
        #expect(launcher.commands.isEmpty)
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
            try await importScript(script, into: session, presenter: nil, launcher: failing)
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
        ) == ["-bail", "./-bail.db"])
        #expect(SQLCLIImporter.buildArguments(
            for: .sqlite3, fileURL: script, host: nil, port: nil, database: "/data/app.db", user: nil
        ) == ["-bail", "/data/app.db"])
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
