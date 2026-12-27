import AppKit
import BerryCore
import BerryDriverKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

public struct ImportSQLOptions: Sendable, Equatable {
    public var stopOnError: Bool = true
    public var useCLIIfAvailable: Bool = false
    public var wrapInTransaction: Bool = false

    public init(stopOnError: Bool = true, useCLIIfAvailable: Bool = false, wrapInTransaction: Bool = false) {
        self.stopOnError = stopOnError
        self.useCLIIfAvailable = useCLIIfAvailable
        self.wrapInTransaction = wrapInTransaction
    }

    /// How a command-line client runs the script, so it stops and rolls
    /// back as the in-process import does with the same options.
    var cliScriptOptions: CLIScriptOptions {
        CLIScriptOptions(stopOnError: stopOnError, singleTransaction: wrapInTransaction)
    }

    /// These options as `session` runs them. One without transactions is
    /// sent no statement that opens or ends one, on either import path,
    /// whatever the toggle held.
    func resolved(for session: Session) -> ImportSQLOptions {
        var options = self
        options.wrapInTransaction = wrapInTransaction && session.supportsTransactions
        return options
    }
}

public struct ImportSQLSheet: View {
    let session: Session
    let running: RunningWorkList
    /// The transaction of the session, which an import in one transaction
    /// joins when it is open.
    var transaction: TransactionController?
    var onDismiss: () -> Void
    var onSuccess: (() -> Void)?

    @State private var selectedFileURL: URL?
    @State private var options: ImportSQLOptions
    @State private var isRunning = false
    @State private var executedCount = 0
    @State private var failureCount = 0
    @State private var errorMessage: String?
    @State private var progressMessage: String?
    /// The import while its file is read for a command-line client, which
    /// can take a while and has changed nothing. Cancel ends it then.
    @State private var checking: RunningWorkList.Work?
    @State private var isFinished = false
    /// The client found on this machine for the session's database, if any.
    /// A sandboxed build cannot run the clients Homebrew installs, so it
    /// finds no mysql client; the option is shown only for a client that was
    /// found, instead of being shown and then silently ignored.
    @State private var cliClient: (executable: CLIExecutable, url: URL)?

    init(
        session: Session, running: RunningWorkList, transaction: TransactionController? = nil, initialFileURL: URL? = nil,
        options: ImportSQLOptions = ImportSQLOptions(), onDismiss: @escaping () -> Void, onSuccess: (() -> Void)? = nil
    ) {
        self.session = session
        self.running = running
        self.transaction = transaction
        self._selectedFileURL = State(initialValue: initialFileURL)
        self._options = State(initialValue: options)
        self.onDismiss = onDismiss
        self.onSuccess = onSuccess
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(L("Import SQL File"), systemImage: "arrow.down.doc").font(.headline)
                if let label = session.protection.label { EnvironmentBadge(label: label) }
                Spacer()
            }
            .padding(12)
            Divider()

            Form {
                HStack {
                    TextField(L("File"), text: .constant(selectedFileURL?.path(percentEncoded: false) ?? L("No file selected")))
                        .disabled(true)
                    Button(L("Browse…")) { pickFile() }
                        .disabled(isRunning)
                }

                Toggle(L("Stop on first error"), isOn: $options.stopOnError)
                if session.supportsTransactions {
                    Toggle(L("Wrap in single transaction"), isOn: $options.wrapInTransaction)
                    if session.dialect.transactions.ddl == .implicitCommit {
                        Text(L("MySQL and MariaDB save the import so far at each CREATE, ALTER or DROP, so a rollback cannot undo it."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(L("Each statement is saved as it runs. If one fails, the ones before it stay applied and cannot be rolled back."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let client = cliClient, Self.showsCLIToggle(useCLIIfAvailable: options.useCLIIfAvailable, fileSize: fileSize) {
                    Toggle(String(format: L("Import with %@"), client.executable.binaryName), isOn: $options.useCLIIfAvailable)
                }
            }
            .padding(16)

            if isRunning || isFinished {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        if isRunning { ProgressView().controlSize(.small) }
                        Text(progressMessage ?? (isRunning ? L("Importing… \(executedCount) statements executed") : L("Import finished: \(executedCount) succeeded, \(failureCount) failed")))
                            .font(.callout)
                    }
                    if let errorMessage {
                        // Up to cliErrorHeadLines + cliErrorTailLines + 1
                        // lines of client output; the sheet's height is fixed.
                        ScrollView {
                            Text(errorMessage).font(.caption).foregroundStyle(.red)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 110)
                    }
                }
                .padding(12)
            }

            Spacer()
            Divider()
            HStack {
                Spacer()
                Button(L("Cancel")) { if let checking { checking.stop() } else { onDismiss() } }
                    .disabled(isRunning && checking == nil)
                Button(isFinished ? L("Done") : L("Import"), action: isFinished ? onDismiss : startImport)
                    .buttonStyle(.borderedProminent)
                    .disabled(selectedFileURL == nil || isRunning)
                    .startsWrite()
            }
            .padding(12)
        }
        // A command-line client connects on its own, outside the transaction.
        .openTransactionBanner(options.useCLIIfAvailable && cliClient != nil ? nil : transaction, session: session)
        .connectionWaitBanner(session)
        .quittingAsks(while: isRunning)
        .frame(width: 520, height: 400)
        .task {
            let driver = session.config.driver
            cliClient = await Task.detached {
                Self.cliClient(for: driver, find: SQLCLIImporter.findExecutable)
            }.value
        }
    }

    private var fileSize: Int64? {
        guard let url = selectedFileURL else { return nil }
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize else { return nil }
        return Int64(size)
    }

    /// Whether the sheet offers the command-line client: for a file over
    /// 500 MB, and while the option is on whatever the size, since it still
    /// decides how a smaller file picked afterwards is imported and a
    /// client error can say to turn it off.
    nonisolated static func showsCLIToggle(useCLIIfAvailable: Bool, fileSize: Int64?) -> Bool {
        useCLIIfAvailable || (fileSize ?? 0) > 500 * 1024 * 1024
    }

    /// The message for a statement the server rejected, with the line of
    /// the script it starts on.
    nonisolated static func failureMessage(_ description: String, line: Int) -> String {
        L("Import failed at line \(line): \(description)")
    }

    /// Lines kept from the start and the end of a client's error output.
    /// A continue-on-error run prints one error per failed statement and
    /// every notice, often thousands of lines; the first lines name the
    /// first failure, and the last three hold the error that stopped a run
    /// (psql's ERROR line, the statement's LINE and a caret under it).
    nonisolated static let cliErrorHeadLines = 12
    nonisolated static let cliErrorTailLines = 4

    /// The message for a command-line import that failed. An option the
    /// client cannot honour is described with the toggles' labels as the
    /// sheet shows them, which are translated, unlike BerryCore's text.
    /// `bundle` holds the translations; tests pass a single language's.
    nonisolated static func cliFailureMessage(_ error: any Error, bundle: Bundle = berryModuleBundle) -> String {
        if let error = error as? ClientPasswordFileError {
            return passwordFileFailureMessage(error, bundle: bundle)
        }
        if error is BackupFileError { return scriptFailureMessage(error, bundle: bundle) }
        if case CLIScriptOptionError.singleTransactionUnsupported(let executable) = error {
            let name = executable.binaryName
            let wrap = String(localized: "Wrap in single transaction", bundle: bundle)
            let useCLI = String(format: String(localized: "Import with %@", bundle: bundle), name)
            return String(
                localized: "\(name) cannot run the import inside a single transaction. Turn off \"\(wrap)\", or turn off \"\(useCLI)\" to import without the command-line client.",
                bundle: bundle
            )
        }
        if case ExternalToolError.databaseUnknown = error {
            let name = CLIExecutable.mysql.binaryName
            let useCLI = String(format: String(localized: "Import with %@", bundle: bundle), name)
            return String(
                localized: "\(name) was not started: the current database of the connection is not known. Choose the database again, or turn off \"\(useCLI)\" to import without the command-line client.",
                bundle: bundle
            )
        }
        switch error as? ExternalToolError {
        case .clientCommand(let command, let executable, let line):
            let name = executable.binaryName
            return String(
                localized: "Line \(line): \(command) is a command of the program \(name), not SQL, and is not run from a file. Nothing was run. Remove the line, or run the file with \(name) in Terminal if you trust it.",
                bundle: bundle
            )
        case .clientStatement(let statement, let executable, let line):
            let name = executable.binaryName
            let useCLI = String(format: String(localized: "Import with %@", bundle: bundle), name)
            return String(
                localized: "Line \(line): \(name) does not run \(statement) here. Nothing was run. Remove the line, or turn off \"\(useCLI)\" to import without the command-line client.",
                bundle: bundle
            )
        case .unendedUse(let line):
            return String(
                localized: "Line \(line): this USE has no ; at its end, so mysql would read the next line as part of it. Nothing was run. Add the ; and start the import again.",
                bundle: bundle
            )
        case .scriptChanged:
            return String(
                localized: "The file was changed while it was being checked. Nothing was run. Start the import again.",
                bundle: bundle
            )
        case .psqlTooOld:
            return String(
                localized: "This psql cannot switch off its own commands. Nothing was run. Install version 18, 17.6, 16.10, 15.14, 14.19, 13.22 or a later one.",
                bundle: bundle
            )
        case .tunnelRefused(let name, let isBundled, let output):
            let useCLI = String(format: String(localized: "Import with %@", bundle: bundle), name)
            let wayOut = String(
                localized: "Turn off \"\(useCLI)\" to import without the command-line client.", bundle: bundle)
            let message = tunnelRefusal(tool: name, isBundled: isBundled, wayOut: wayOut, bundle: bundle)
            return output.isEmpty ? message : message + "\n" + cappedCLIError(output, bundle: bundle)
        default:
            return cappedCLIError(error.localizedDescription, bundle: bundle)
        }
    }

    /// Why a tool could not use the tunnel, and what the person can do. Only a
    /// tool of their own can be a script.
    nonisolated static func tunnelRefusal(
        tool name: String, isBundled: Bool, wayOut: String, bundle: Bundle
    ) -> String {
        let reason = String(
            localized: "\(name) could not use the SSH tunnel: macOS did not show that \(name) itself made the connection, so BerryDB closed it.",
            bundle: bundle
        )
        let script = String(
            localized: "If \(name) is a script that starts another program, install the program itself.", bundle: bundle)
        return (isBundled ? [reason, wayOut] : [reason, script, wayOut]).joined(separator: " ")
    }

    /// Why a client tool could not be handed the connection's password, in
    /// the app's language. The text never holds the password.
    nonisolated static func passwordFileFailureMessage(
        _ error: ClientPasswordFileError, bundle: Bundle = berryModuleBundle
    ) -> String {
        switch error {
        case .unsupportedCharacter(let executable):
            let name = executable.binaryName
            return String(
                localized: "\(name) was not started: the connection's password, user name or host contains a line break or a null character, which the file it reads the password from cannot hold.",
                bundle: bundle
            )
        case .passwordTooLong(let executable):
            let name = executable.binaryName
            return String(
                localized: "\(name) was not started: the connection's password is too long for the file it reads the password from.",
                bundle: bundle
            )
        case .directoryNotPrivate:
            return String(
                localized: "The command-line client was not started: the folder for password files in the temporary directory does not belong to this user alone.",
                bundle: bundle
            )
        }
    }

    /// `output` with the lines between its first `cliErrorHeadLines` and
    /// last `cliErrorTailLines` replaced by a count of them.
    nonisolated static func cappedCLIError(_ output: String, bundle: Bundle) -> String {
        let lines = output.components(separatedBy: "\n")
        let omitted = lines.count - cliErrorHeadLines - cliErrorTailLines
        guard omitted > 1 else { return output }
        let marker = String(localized: "[\(omitted) more lines not shown]", bundle: bundle)
        return (lines.prefix(cliErrorHeadLines) + [marker] + lines.suffix(cliErrorTailLines)).joined(separator: "\n")
    }

    /// The command-line client that imports a script for `driver`, when
    /// `find` locates it.
    nonisolated static func cliClient(
        for driver: DriverID,
        find: (CLIExecutable) -> URL?
    ) -> (executable: CLIExecutable, url: URL)? {
        let executable: CLIExecutable
        switch driver {
        case .postgres: executable = .psql
        case .mysql: executable = .mysql
        case .sqlite: executable = .sqlite3
        default: return nil
        }
        return find(executable).map { (executable, $0) }
    }

    private func pickFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "sql"), .gzip].compactMap(\.self)
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK {
            selectedFileURL = panel.url
        }
    }

    /// What a direct import has run so far, and how it ended.
    struct DirectImportResult {
        var executed = 0
        var failed = 0
        var errorMessage: String?
        /// A failed statement ended the run, so the rest of the script did
        /// not run: `stopOnError` was on, or the transaction was lost.
        var stoppedOnError = false
        /// See `SQLScriptRunner.Report.isAtomic`.
        var isAtomic = false

        var succeeded: Bool { !stoppedOnError && errorMessage == nil }

        init() {}

        init(_ report: SQLScriptRunner.Report) {
            executed = report.succeeded
            failed = report.failed
            stoppedOnError = report.stoppedBy != nil
            isAtomic = report.isAtomic
            errorMessage = message(for: report)
        }

        /// The error that ended the run says more than the ones before it.
        private func message(for report: SQLScriptRunner.Report) -> String? {
            func text(_ failure: SQLScriptRunner.Failure) -> String {
                failureMessage(writeFailureMessage(failure.error), line: failure.line)
            }
            if let error = report.transactionError { return writeFailureMessage(error) }
            if let error = report.readError { return scriptFailureMessage(error) }
            if let failure = report.stoppedBy {
                let note = ImportSQLSheet.lostConnectionNote(report)
                return [text(failure), note].compactMap(\.self).joined(separator: "\n")
            }
            let shown = [report.failures.first, report.refusedCommit].compactMap(\.self).map(text)
            return shown.isEmpty ? nil : shown.joined(separator: "\n")
        }
    }

    /// How far a file came whose connection was lost, nil for any other end.
    nonisolated static func lostConnectionNote(
        _ report: SQLScriptRunner.Report, bundle: Bundle = berryModuleBundle
    ) -> String? {
        guard report.lostConnection else { return nil }
        guard let line = report.lastLine else {
            return String(
                localized: "The connection was lost before the server confirmed a statement, and the rest of the file was not run.",
                bundle: bundle
            )
        }
        return String(
            localized: "The connection was lost, and the rest of the file was not run. The last statement that the server confirmed starts at line \(line).",
            bundle: bundle
        )
    }

    /// What a wrapped import that failed left in the database, added to its
    /// error: the counts of the sheet also include what was undone. `kept` is
    /// how many statements stay applied; `isAtomic` is false when one of them
    /// committed the transaction.
    nonisolated static func wrappedFailureNote(isAtomic: Bool, kept: Int, bundle: Bundle = berryModuleBundle) -> String {
        if isAtomic {
            return String(localized: "The import was rolled back, so nothing was imported.", bundle: bundle)
        }
        return String(
            localized: "A statement in the script committed the transaction, so it could not be rolled back. Statements that stay applied: \(kept)",
            bundle: bundle
        )
    }

    /// Runs the script at `fileURL` one statement at a time on the session's
    /// connection, inside a transaction only when the options resolved for
    /// the session ask for one. In one, `stopOnError` off undoes each failed
    /// statement on its own so that every failure is counted, and any
    /// failure still rolls everything back at the end. `report` gets the
    /// result so far, for the sheet's progress: every 50 statements, after
    /// each failure, and once the script has run, before the transaction
    /// ends. The file is approved once as a script before anything runs.
    @MainActor
    static func importDirectly(
        from fileURL: URL,
        on session: Session,
        options requested: ImportSQLOptions,
        presenter: (any WritePrompter)? = QueryService.writePrompter,
        report: (DirectImportResult) -> Void
    ) async -> DirectImportResult {
        let options = requested.resolved(for: session)
        do {
            let ended = try await SQLScriptRunner.run(
                fileURL, on: session,
                options: .init(stopOnError: options.stopOnError, wrapInTransaction: options.wrapInTransaction), presenter: presenter
            ) { report(DirectImportResult($0)) }
            var result = DirectImportResult(ended)
            if options.wrapInTransaction, let message = result.errorMessage, let note = rollbackNote(ended) {
                result.errorMessage = message + "\n" + note
            }
            return result
        } catch {
            var result = DirectImportResult()
            result.errorMessage = scriptFailureMessage(error)
            return result
        }
    }

    /// What a wrapped run that failed left behind, nil when that is not known.
    private static func rollbackNote(_ report: SQLScriptRunner.Report) -> String? {
        guard let kept = report.kept else { return nil }
        // The transaction was never opened, so there is none to speak of.
        if report.transactionError != nil, !report.isAtomic { return nil }
        return wrappedFailureNote(isAtomic: report.isAtomic, kept: kept)
    }

    /// Why a script did not run, or did not run to its end, in the app's
    /// language where BerryCore's own text is English only.
    nonisolated static func scriptFailureMessage(_ error: any Error, bundle: Bundle = berryModuleBundle) -> String {
        if let error = error as? SQLStreamError { return readFailureMessage(error, bundle: bundle) }
        guard let refusal = error as? BackupFileError else { return writeFailureMessage(error, bundle: bundle) }
        return switch refusal {
        case .unknownFormat:
            String(localized: "This backup was made by a newer version of BerryDB. Update the app to restore it. Nothing was run.", bundle: bundle)
        case .otherEngine(let engine):
            String(
                localized: "This backup was made from another database engine (\(engine.rawValue)), so it cannot be restored here. Nothing was run.",
                bundle: bundle
            )
        case .incomplete:
            String(
                localized: "This backup is not complete: its last line is missing. It may have been cut off. Nothing was run.",
                bundle: bundle
            )
        case .damaged:
            String(
                localized: "This backup is not as it was written: it was damaged, cut off or edited. An edited one runs as a plain script once the lines that start with “-- BerryDB” are removed. Nothing was run.",
                bundle: bundle
            )
        }
    }

    private nonisolated static func readFailureMessage(_ error: SQLStreamError, bundle: Bundle) -> String {
        switch error {
        case .unfinishedStatement(let line):
            String(localized: "Line \(line): the file ends in the middle of this statement. It may have been cut off.", bundle: bundle)
        case .unmarkedBody(let line):
            String(
                localized: "Line \(line): the file does not mark where the body of this routine ends, so part of it could run as statements of its own. In a MySQL or MariaDB file, put DELIMITER ;; before it and ;; after it. A file of another database engine cannot be used here.",
                bundle: bundle
            )
        case .batchCount(let count, let line):
            String(
                localized: "Line \(line): GO \(count) cannot be run. A batch can be repeated up to 10,000 times if it is shorter than 1 MB, and all its rounds together can have at most 1,000,000 statements.",
                bundle: bundle
            )
        case .batchSeparatorLine(let line):
            String(
                localized: "Line \(line): GO ends a batch only on a line of its own, with nothing after it but a count or a comment.",
                bundle: bundle
            )
        case .batchTooLong(let line):
            String(localized: "Line \(line): this statement needs a batch of its own. Put GO on a line before it.", bundle: bundle)
        case .damagedBackup(let line):
            String(
                localized: "Line \(line): the backup is damaged or was changed: the object named here does not follow, or is not complete.",
                bundle: bundle
            )
        case .invalidEncoding, .copyFromStandardInput, .psqlCommand, .delimiterWithoutString, .delimiterWithBackslash,
             .delimiterInsideStatement:
            error.localizedDescription
        }
    }

    /// Runs `client`, a command-line client or `pg_restore` that reads the
    /// file of its plan itself, once the gate for client tools approves the
    /// run. The tool sends its statements without `QueryService`, so this
    /// approval is the only one they get. On production the database name
    /// is typed first, in a dialog that names the tool, its flags and what
    /// reading ahead found in the file. Throws `DriverError.cancelled`
    /// without starting the tool when refused. `invocation` builds the
    /// arguments and environment for the session, given which client a
    /// `mysql` binary is and the database that program starts in; it is
    /// called only for an approved run, since it can export the keychain's
    /// roots to a file. `launcher` starts the tool; nil is the app's own.
    nonisolated static func runApprovedClient(
        _ client: ExternalToolPlan,
        on session: Session,
        presenter: (any WritePrompter)? = QueryService.writePrompter,
        launcher: (any ExternalToolLauncher)? = nil,
        onChecked: @MainActor @Sendable () -> Void = {},
        invocation: @Sendable (MySQLClientFlavor?, StatementDatabase) throws -> CLIInvocation
    ) async throws -> ExternalToolOutput {
        let approved = try await ExternalToolGate.approve(
            client, on: session, presenter: presenter, launcher: launcher, onChecked: onChecked
        )
        defer { approved.finish() }
        let built = try invocation(try await approved.mysqlClient(), approved.database)
        defer { built.removeTemporaryFiles() }
        return try await approved.launch(built)
    }

    /// The client run that imports `fileURL` into `session`, and the
    /// script options it runs with: `requested` resolved for the session's
    /// driver, so a driver without transactions is never asked for one.
    nonisolated static func cliImport(
        of fileURL: URL,
        into session: Session,
        executable: CLIExecutable,
        mysqlClient: MySQLClientFlavor?,
        startingIn database: StatementDatabase? = nil,
        options requested: ImportSQLOptions,
        inheritedEnvironment: [String: String]
    ) throws -> (invocation: CLIInvocation, scriptOptions: CLIScriptOptions) {
        let scriptOptions = requested.resolved(for: session).cliScriptOptions
        let invocation = try session.cliInvocation(
            for: executable,
            fileURL: fileURL,
            mysqlClient: mysqlClient,
            database: database,
            inheritedEnvironment: inheritedEnvironment,
            scriptOptions: scriptOptions
        )
        return (invocation, scriptOptions)
    }

    /// Imports the script at `fileURL` into `session` with the command-line
    /// client at `exeURL`, and throws what the client reported when the
    /// script failed. `options` are the sheet's as resolved for the
    /// session, so the flags the approval shows are the ones the client
    /// gets. `onChecked` is called once the whole file has been read; the
    /// import cannot be cancelled after that.
    nonisolated static func runCLIImport(
        fileURL: URL,
        into session: Session,
        executable: CLIExecutable,
        exeURL: URL,
        options: ImportSQLOptions,
        presenter: (any WritePrompter)? = QueryService.writePrompter,
        launcher: (any ExternalToolLauncher)? = nil,
        onChecked: @MainActor @Sendable () -> Void = {}
    ) async throws {
        do {
            try BackupFileHeader.check(fileURL, for: session.config.driver)
            try await BackupCheck.beforeRestore(fileURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch let refusal as BackupFileError {
            throw refusal
        } catch {
            // Reading the whole file for the client's own commands reports
            // why it cannot be read.
        }
        let scriptOptions = options.cliScriptOptions
        let plan = ExternalToolPlan(
            executable: executable, executableURL: exeURL, fileURL: fileURL, scriptOptions: scriptOptions
        )
        let output = try await runApprovedClient(
            plan, on: session, presenter: presenter, launcher: launcher, onChecked: onChecked
        ) { mysqlClient, database in
            try cliImport(
                of: fileURL,
                into: session,
                executable: executable,
                mysqlClient: mysqlClient,
                startingIn: database,
                options: options,
                inheritedEnvironment: ProcessInfo.processInfo.environment
            ).invocation
        }
        if let failure = SQLCLIImporter.scriptFailure(
            for: executable,
            scriptOptions: scriptOptions,
            terminationStatus: output.terminationStatus,
            standardOutput: String(decoding: output.standardOutput, as: UTF8.self),
            standardError: String(decoding: output.standardError, as: UTF8.self)
        ) {
            throw NSError(
                domain: "SQLCLIImporter",
                code: Int(output.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: failure]
            )
        }
    }

    func startImport() {
        guard let fileURL = selectedFileURL else { return }
        // Read once: the toggles stay editable while the import runs.
        let importOptions = options.resolved(for: session)
        isRunning = true
        errorMessage = nil
        progressMessage = nil
        executedCount = 0
        failureCount = 0

        let file = fileURL.lastPathComponent
        running.start(.runningImport(of: file, isUndone: importOptions.wrapInTransaction && session.undoesAll)) { work in
            if importOptions.useCLIIfAvailable, let (cliExe, exeURL) = cliClient,
               !BackupFileHeader.isUnsafeForClient(fileURL, of: session.config.driver) {
                checking = work
                progressMessage = L("Checking the file…")
                do {
                    try await Self.runCLIImport(
                        fileURL: fileURL, into: session, executable: cliExe, exeURL: exeURL, options: importOptions
                    ) {
                        checking = nil
                        work.item = .runningClient(cliExe.binaryName, file: file)
                        progressMessage = String(format: L("Importing via %@…"), cliExe.binaryName)
                    }
                    await MainActor.run {
                        executedCount = 1
                        progressMessage = nil
                        isRunning = false
                        isFinished = true
                        onSuccess?()
                    }
                } catch is CancellationError {
                    // Thrown only before the question, also when Cancel was
                    // pressed as the check ended.
                    checking = nil
                    progressMessage = nil
                    isRunning = false
                } catch {
                    await MainActor.run {
                        checking = nil
                        failureCount = 1
                        errorMessage = Self.cliFailureMessage(error)
                        progressMessage = nil
                        isRunning = false
                        isFinished = true
                    }
                }
                return
            }

            let result = await Self.importDirectly(from: fileURL, on: session, options: importOptions) { progress in
                work.item = .runningImport(of: file, isUndone: progress.isAtomic && session.undoesAll)
                executedCount = progress.executed
                failureCount = progress.failed
                errorMessage = progress.errorMessage
            }

            await MainActor.run {
                executedCount = result.executed
                failureCount = result.failed
                errorMessage = result.errorMessage
                isRunning = false
                isFinished = true
                if result.succeeded {
                    onSuccess?()
                }
            }
        }
    }
}
