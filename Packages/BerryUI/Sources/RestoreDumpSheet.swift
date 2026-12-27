import AppKit
import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

public struct RestoreDumpState: Sendable, Equatable {
    public var cleanBeforeRestore: Bool = false
    /// On by default: a dump is most often restored into another server,
    /// such as production into a local database, where the original roles
    /// do not exist. Turned off, the original owners and grants are kept,
    /// for a target server that has the same roles.
    public var skipOwnershipAndPrivileges: Bool = true
    public var inspectionResult: DumpInspectionResult?

    public init(
        cleanBeforeRestore: Bool = false,
        skipOwnershipAndPrivileges: Bool = true,
        inspectionResult: DumpInspectionResult? = nil
    ) {
        self.cleanBeforeRestore = cleanBeforeRestore
        self.skipOwnershipAndPrivileges = skipOwnershipAndPrivileges
        self.inspectionResult = inspectionResult
    }
}

public struct RestoreDumpSheet: View {
    let session: Session?
    let dataSourceSession: DataSourceSession?
    let running: RunningWorkList
    var onDismiss: () -> Void
    var onSuccess: (() -> Void)?

    @State private var fileURL: URL?
    /// Counts the files that were chosen: the same one can have changed since.
    @State private var choice = 0
    /// Until the window knows what the file is and what to warn about.
    @State private var isReading: Bool
    @State private var isDownloading = false
    @State private var state = RestoreDumpState()
    @State private var isRestoring = false
    @State private var confirmDanger = false
    @State private var statusMessage: String?
    @State private var isFinished = false
    @State private var finishedWithWarnings = false
    @State private var restoreLog: String?
    @State private var scriptOptions: SQLScriptRunner.Options
    /// The file opens a transaction itself, so none can be put around it.
    @State private var scriptOpensTransaction = false
    /// How much of the script has run, from 0 to 1.
    @State private var fraction: Double?
    /// The backup has times of a zone it does not name.
    @State private var lacksTimeZone = false
    /// Whether the tables of the backup are from one moment, in words.
    @State private var momentText: String?
    /// What the bundle at `fileURL` holds, once that is read.
    @State private var bundle: BundleRestoreChoices?

    /// `initialFileURL` is the file the sheet opens with; another one can be
    /// chosen.
    init(
        session: Session?, dataSourceSession: DataSourceSession?, running: RunningWorkList, initialFileURL: URL? = nil,
        bundle: BundleRestoreChoices? = nil, onDismiss: @escaping () -> Void, onSuccess: (() -> Void)? = nil
    ) {
        self._fileURL = State(initialValue: initialFileURL)
        self._isReading = State(initialValue: initialFileURL != nil)
        self._bundle = State(initialValue: bundle)
        self._scriptOptions = State(initialValue: session.map(SQLScriptRunner.Options.restore(on:)) ?? .init())
        self.session = session
        self.dataSourceSession = dataSourceSession
        self.running = running
        self.onDismiss = onDismiss
        self.onSuccess = onSuccess
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(L("Restore Database from Dump"), systemImage: "arrow.counterclockwise.circle").font(.headline)
                if let label = (session?.protection ?? dataSourceSession?.protection)?.label { EnvironmentBadge(label: label) }
                Spacer()
            }
            .padding(12)
            Divider()

            Form {
                HStack {
                    TextField(L("Dump File"), text: .constant(fileURL?.path(percentEncoded: false) ?? L("Select dump file…")))
                        .disabled(true)
                    Button(L("Browse…")) { pickFile() }
                        .disabled(isRestoring)
                }

                if let inspection = state.inspectionResult {
                    Section {
                        HStack {
                            Text(L("Format:"))
                            Spacer()
                            Text(formatDescription(inspection.format))
                                .font(.callout.bold())
                        }
                        if let dialect = inspection.detectedDialectName {
                            HStack {
                                Text(L("Detected Engine:"))
                                Spacer()
                                Text(dialect)
                                    .font(.callout)
                            }
                        }
                        if let momentText {
                            HStack {
                                Text(L("Moment:"))
                                Spacer()
                                Text(momentText).font(.callout)
                            }
                        }
                    }
                }

                // Only pg_restore can drop what it restores or leave out
                // ownership and grants; a SQL script runs as written.
                if state.inspectionResult?.format == .postgresCustomDump {
                    Toggle(L("Drop / Clean existing objects before restore"), isOn: $state.cleanBeforeRestore)
                        .disabled(isRestoring)
                    Toggle(isOn: $state.skipOwnershipAndPrivileges) {
                        Text(L("Skip original owners and privileges"))
                        Text(L("Restored objects belong to the connecting user. Turn off to keep the dump's owners and grants when this server has the same roles."))
                    }
                    .disabled(isRestoring)
                }

                if lacksTimeZone {
                    Text(L("This backup is from an earlier version. Its TIMESTAMP values are in the time zone of the server it came from, which the file does not name. If this connection is in another one, they are shifted. To keep them, first set it here with SET SESSION time_zone."))
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }

                if let session, runsScript { scriptToggles(session) }

                if bundle == nil {
                    confirmation(L("I understand this operation will overwrite existing database data"), isOn: $confirmDanger)
                }
            }
            .padding(16)

            if let bundle = Binding($bundle) {
                VStack(alignment: .leading, spacing: 10) {
                    BundleRestoreView(bundle: bundle).disabled(isRestoring || isFinished)
                    if let changes = bundle.wrappedValue.confirmation { confirmation(changes, isOn: bundle.isAgreed) }
                }
                .padding(.horizontal, 16).padding(.bottom, 12)
            }

            if isReading || isRestoring || isFinished || statusMessage != nil {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        if isReading || isRestoring {
                            if let fraction {
                                ProgressView(value: fraction).frame(width: 120)
                            } else {
                                ProgressView().controlSize(.small)
                            }
                        }
                        Text(statusText)
                            .font(.callout)
                            .foregroundStyle(statusColor)
                    }
                    if let restoreLog {
                        ScrollView {
                            Text(restoreLog)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                        }
                        .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                }
                .padding(12)
            }

            Spacer(minLength: 0)
            Divider()
            HStack {
                Spacer()
                Button(L("Cancel"), action: onDismiss)
                    .disabled(isRestoring)
                Button(isFinished ? L("Done") : L("Restore"), action: isFinished ? onDismiss : startRestore)
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(!isFinished && (!canRestore || isRestoring))
                    .startsWrite()
            }
            .padding(12)
        }
        .connectionWaitBanner(session)
        .quittingAsks(while: isRestoring)
        .frame(width: 540, height: height)
        .task(id: choice) { if let fileURL, isReading { await read(fileURL) } }
    }

    private var height: CGFloat {
        if bundle != nil { return 600 }
        return (restoreLog == nil ? 400 : 520) + (lacksTimeZone ? 72 : 0)
    }

    private func confirmation(_ text: String, isOn: Binding<Bool>) -> some View {
        Toggle(text, isOn: isOn)
            .disabled(isRestoring)
            .foregroundStyle(.red)
    }

    private var canRestore: Bool {
        guard fileURL != nil, !isReading, state.inspectionResult != nil else { return false }
        return dataSourceSession == nil ? confirmDanger : bundle?.isReady == true
    }

    /// The file is a SQL script, which `SQLScriptRunner` reads.
    private var runsScript: Bool { Self.isScript(state.inspectionResult?.format) }

    private nonisolated static func isScript(_ format: DumpFormat?) -> Bool {
        switch format {
        case .postgresPlainSQL, .mysqlPlainSQL, .genericSQL, .gzippedSQL, .unknown: true
        case .postgresCustomDump, .sqliteBinary, .berryBundle, nil: false
        }
    }

    @ViewBuilder
    private func scriptToggles(_ session: Session) -> some View {
        Toggle(L("Stop on first error"), isOn: $scriptOptions.stopOnError)
            .disabled(isRestoring)
        if !session.supportsTransactions || session.dialect.transactions.ddl == .implicitCommit {
            Text(L("Each statement is saved as it runs. If one fails, the ones before it stay applied and cannot be rolled back."))
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            Toggle(L("Wrap in single transaction"), isOn: $scriptOptions.wrapInTransaction)
                .disabled(isRestoring || scriptOpensTransaction)
            if scriptOpensTransaction {
                Text(L("The file opens a transaction itself."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var statusText: String {
        if isDownloading { return L("Downloading the backup, which is not on this Mac…") }
        if isReading { return L("Reading the file…") }
        return statusMessage ?? (isRestoring ? L("Restoring…") : L("Restore complete"))
    }

    private var statusColor: Color {
        if isReading || isRestoring || statusMessage == nil { return .primary }
        if finishedWithWarnings { return .orange }
        return isFinished ? .primary : .red
    }

    /// Lines of pg_restore output kept for display; see `RestoreLog.truncated`.
    private static let maxLogLines = 400

    private func formatDescription(_ format: DumpFormat) -> String {
        switch format {
        case .postgresCustomDump: return "PostgreSQL Custom Binary Dump (pg_dump -Fc)"
        case .postgresPlainSQL: return "PostgreSQL Plain SQL Script"
        case .mysqlPlainSQL: return "MySQL Plain SQL Dump"
        case .sqliteBinary: return "SQLite Database File"
        case .gzippedSQL: return "Gzip Compressed SQL Dump"
        case .berryBundle: return "BerryDB Multi-Table Bundle"
        case .genericSQL: return "Generic SQL Script"
        case .unknown: return "Unknown format"
        }
    }

    /// Whether the tables of a backup of this app are from one moment.
    static func moment(of header: BackupFileHeader) -> String {
        guard case .format2(let header) = header else { return L("Not recorded") }
        return switch header.consistency {
        case .snapshot: L("All tables from the same moment")
        case .none: L("Tables were read one after another")
        }
    }

    private func pickFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            fileURL = url
            isReading = true
            isDownloading = false
            choice += 1
            state.inspectionResult = nil
            momentText = nil
            lacksTimeZone = false
            statusMessage = nil
            restoreLog = nil
            fraction = nil
            isFinished = false
            bundle = nil
        }
    }

    /// What the start of a file says about it.
    struct FileStart: Sendable {
        let inspection: DumpInspectionResult
        let header: BackupFileHeader?
        /// The script opens a transaction itself.
        let opensTransaction: Bool
    }

    /// Not on the main thread: to open a file of iCloud Drive that is not on
    /// this Mac waits until it is downloaded.
    nonisolated static func start(
        of url: URL, for session: Session?, inspect: @escaping @Sendable (URL) throws -> DumpInspectionResult = DumpInspector.inspect(url:)
    ) async throws -> FileStart {
        try await Task.detached(priority: .userInitiated) {
            let inspection = try inspect(url)
            var opensTransaction = false
            if let session, Self.isScript(inspection.format) { opensTransaction = SQLScriptRunner.opensTransaction(url, on: session) }
            return FileStart(inspection: inspection, header: BackupFileHeader.of(url), opensTransaction: opensTransaction)
        }.value
    }

    /// Whether to warn that the times of the file are of a zone it does not
    /// name. That can take reading the whole file, so it also warns when that
    /// was not found out before `isOver`.
    nonisolated static func lacksTimeZone(_ url: URL, for driver: DriverID, isOver: @escaping @Sendable () -> Bool) async -> Bool {
        let search = Task.detached(priority: .userInitiated) { () -> Bool in
            do {
                return try BackupFileHeader.lacksTimeZone(url, for: driver, isStopped: { Task.isCancelled || isOver() })
            } catch is CancellationError {
                return true
            } catch {
                // The restore says why the file cannot be read.
                return false
            }
        }
        return await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
    }

    /// After each wait another file can have been chosen, which cancels the
    /// task.
    private func read(_ url: URL) async {
        let isAway = await Task.detached { BackupsFolder.needsDownload(url) }.value
        guard !Task.isCancelled else { return }
        isDownloading = isAway
        do {
            let found = try await Self.start(of: url, for: session)
            guard !Task.isCancelled else { return }
            isDownloading = false
            state.inspectionResult = found.inspection
            momentText = found.header.map { Self.moment(of: $0) }
            if let dataSourceSession {
                guard found.inspection.format == .berryBundle else { throw NotABundle() }
                let choices = try await BundleRestoreChoices(of: url, for: dataSourceSession)
                guard !Task.isCancelled else { return }
                bundle = choices
            } else if let session {
                if runsScript {
                    scriptOpensTransaction = found.opensTransaction
                    let options = SQLScriptRunner.Options.restore(on: session)
                    scriptOptions.wrapInTransaction = options.wrapInTransaction && !found.opensTransaction
                }
                let end = ContinuousClock.now.advanced(by: .seconds(10))
                let isUnnamed = await Self.lacksTimeZone(url, for: session.config.driver, isOver: { ContinuousClock.now >= end })
                guard !Task.isCancelled else { return }
                lacksTimeZone = isUnnamed
            }
        } catch {
            guard !Task.isCancelled else { return }
            isDownloading = false
            statusMessage = error.localizedDescription
        }
        isReading = false
    }

    private struct NotABundle: LocalizedError {
        var errorDescription: String? { L("SQL dumps cannot be restored into a NoSQL/vector connection.") }
    }

    /// Restores the archive at `fileURL` into `session` with the pg_restore
    /// at `exeURL`, once the gate for client tools approves the run, and
    /// returns how it ended with what it printed. `clean` and
    /// `skipOwnershipAndPrivileges` are the sheet's toggles as they stood
    /// when the restore was started: the approval shows the flags they
    /// become, and pg_restore gets the same ones.
    nonisolated static func runPGRestore(
        fileURL: URL,
        exeURL: URL,
        session: Session,
        clean: Bool,
        skipOwnershipAndPrivileges: Bool,
        presenter: (any WritePrompter)? = QueryService.writePrompter,
        launcher: (any ExternalToolLauncher)? = nil
    ) async throws -> (PGRestoreOutcome, String) {
        let plan = ExternalToolPlan(
            executable: .pg_restore, executableURL: exeURL, fileURL: fileURL,
            clean: clean, skipOwnershipAndPrivileges: skipOwnershipAndPrivileges
        )
        let output = try await ImportSQLSheet.runApprovedClient(
            plan, on: session, presenter: presenter, launcher: launcher
        ) { _, _ in
            try session.cliInvocation(
                for: .pg_restore,
                fileURL: fileURL,
                mysqlClient: nil,
                inheritedEnvironment: ProcessInfo.processInfo.environment,
                clean: clean,
                skipOwnershipAndPrivileges: skipOwnershipAndPrivileges
            )
        }
        let errorText = String(decoding: output.standardError, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let outcome = PGRestoreOutcome(exitStatus: output.terminationStatus, stderr: errorText)
        let log = errorText.isEmpty && outcome == .failed
            ? "pg_restore exited with status code \(output.terminationStatus)"
            : errorText
        return (outcome, log)
    }

    func startRestore() {
        guard let url = fileURL else { return }
        // Read once: the toggles stay on screen while the approval is asked.
        let clean = state.cleanBeforeRestore
        let skipOwnershipAndPrivileges = state.skipOwnershipAndPrivileges
        let scriptOptions = scriptOptions
        let choices = bundle?.choices ?? [:]
        isRestoring = true
        fraction = nil
        finishedWithWarnings = false
        restoreLog = nil
        statusMessage = L("Starting restore…")

        let isUndone = session?.undoesAll == true && scriptOptions.wrapInTransaction
        let file = url.lastPathComponent
        let dropsFirst = bundle?.dropsFirst == true
        let item: UnsavedWork.Item = dropsFirst ? .runningReplace(of: file) : .runningRestore(of: file, isUndone: isUndone)
        running.start(item) { work in
            do {
                if let session = session {
                    if state.inspectionResult?.format == .berryBundle {
                        throw NSError(
                            domain: "RestoreDumpSheet",
                            code: 2,
                            userInfo: [NSLocalizedDescriptionKey: L("BerryDB bundles cannot be restored into a SQL connection.")]
                        )
                    }

                    if state.inspectionResult?.format == .postgresCustomDump {
                        guard session.config.driver == .postgres else {
                            throw NSError(
                                domain: "RestoreDumpSheet",
                                code: 4,
                                userInfo: [NSLocalizedDescriptionKey: L("PostgreSQL custom dumps can only be restored into a PostgreSQL database.")]
                            )
                        }
                        if let exeURL = SQLCLIImporter.findExecutable(.pg_restore) {
                            work.item = .runningClient(CLIExecutable.pg_restore.binaryName, file: url.lastPathComponent)
                            let (outcome, log) = try await Self.runPGRestore(
                                fileURL: url, exeURL: exeURL, session: session,
                                clean: clean, skipOwnershipAndPrivileges: skipOwnershipAndPrivileges
                            )
                            let shownLog = log.isEmpty ? nil : RestoreLog.truncated(log, maxLines: Self.maxLogLines)
                            await MainActor.run {
                                restoreLog = shownLog
                                isRestoring = false
                                switch outcome {
                                case .succeeded:
                                    statusMessage = L("Restore completed successfully via pg_restore.")
                                    isFinished = true
                                    onSuccess?()
                                case .completedWithIgnoredErrors(let count):
                                    statusMessage = String(
                                        format: L("Restore finished, but pg_restore skipped %d failed statement(s). Check the log below."),
                                        count
                                    )
                                    finishedWithWarnings = true
                                    isFinished = true
                                    onSuccess?()
                                case .failed:
                                    statusMessage = L("pg_restore failed. See the log below.")
                                }
                            }
                        } else {
                            throw NSError(
                                domain: "RestoreDumpSheet",
                                code: 1,
                                userInfo: [NSLocalizedDescriptionKey: L("pg_restore executable not found. Please install PostgreSQL client tools.")]
                            )
                        }
                    } else {
                        let report = try await SQLScriptRunner.run(url, on: session, options: scriptOptions, onProgress: { report in
                            work.item = .runningRestore(of: url.lastPathComponent, isUndone: report.isAtomic && session.undoesAll)
                            statusMessage = L("Restoring… \(report.succeeded) statement(s) run")
                            if report.byteCount > 0 { fraction = min(1, Double(report.bytesRun) / Double(report.byteCount)) }
                        }, onCheck: { read in
                            Task { @MainActor in
                                guard isRestoring else { return }
                                statusMessage = L("Checking the file…")
                                fraction = read
                            }
                        })
                        statusMessage = Self.headline(of: report)
                        restoreLog = Self.log(of: report)
                        isRestoring = false
                        // With "stop on first error" off, a run that reached
                        // the end of the file is done, whatever failed in it.
                        isFinished = report.reachedEnd && (report.isComplete || !report.isAtomic)
                        finishedWithWarnings = isFinished && !report.isComplete
                        // Also after a failure: what stays applied is new.
                        if report.kept != 0 { onSuccess?() }
                    }
                } else if let ds = dataSourceSession {
                    let result = try await DataSourceBackupService.restore(session: ds, from: url, existing: choices) { done, total, name in
                        Task { @MainActor in
                            guard isRestoring else { return }
                            statusMessage = L("Restoring \(name)…")
                            fraction = Double(done) / Double(max(1, total))
                        }
                    }
                    await MainActor.run {
                        let isClean = result.isClean
                        if isClean && result.skipped == 0 {
                            statusMessage = String(format: L("Restore completed successfully: %d document(s) across %d collection(s)."), result.documents, result.collections)
                        } else {
                            // Shown as the pg_restore path shows statements
                            // it skipped: a warning, with the reasons in the
                            // log below it.
                            statusMessage = DataSourceBackupService.headline(of: result)
                            let lines = result.failures + result.refused
                            restoreLog = lines.isEmpty ? nil : lines.joined(separator: "\n")
                            finishedWithWarnings = !isClean
                        }
                        isRestoring = false
                        isFinished = true
                        onSuccess?()
                    }
                } else {
                    await MainActor.run {
                        statusMessage = L("No active connection to restore into.")
                        isRestoring = false
                    }
                }
            } catch {
                await MainActor.run {
                    statusMessage = Self.failureMessage(error)
                    if case ExternalToolError.tunnelRefused(_, _, let output) = error, !output.isEmpty {
                        restoreLog = RestoreLog.truncated(output, maxLines: Self.maxLogLines)
                    }
                    isRestoring = false
                }
            }
        }
    }

    /// How far a script came and what of it is in the database now.
    nonisolated static func headline(of report: SQLScriptRunner.Report, bundle: Bundle = berryModuleBundle) -> String {
        if report.isComplete {
            return String(localized: "Restore completed successfully: \(report.succeeded) statement(s) executed.", bundle: bundle)
        }
        let run = if let line = report.stoppedBy?.line {
            String(localized: "The restore stopped at line \(line), after \(report.succeeded) statement(s).", bundle: bundle)
        } else if report.reachedEnd {
            String(localized: "The restore reached the end of the file: \(report.succeeded) statement(s) ran, \(report.failed) failed.", bundle: bundle)
        } else {
            String(localized: "The restore did not finish. It ran \(report.succeeded) statement(s).", bundle: bundle)
        }
        let left = switch report.kept {
        case nil: String(localized: "It is not known what of it was saved.", bundle: bundle)
        case 0?: String(localized: "Nothing of it stays in the database.", bundle: bundle)
        case let kept?: String(localized: "Statements that stay applied: \(kept).", bundle: bundle)
        }
        return [run, ImportSQLSheet.lostConnectionNote(report, bundle: bundle), left].compactMap(\.self).joined(separator: " ")
    }

    /// The errors of a script, one per line with the line of the file.
    nonisolated static func log(of report: SQLScriptRunner.Report, bundle: Bundle = berryModuleBundle) -> String? {
        func text(_ failure: SQLScriptRunner.Failure) -> String {
            String(localized: "Line \(failure.line): \(writeFailureMessage(failure.error, bundle: bundle))", bundle: bundle)
        }
        var lines = report.failures.map(text)
        // The list holds the first failures only.
        let last = report.failed > lines.count ? report.stoppedBy : nil
        let omitted = report.failed - lines.count - (last == nil ? 0 : 1)
        if omitted > 0 { lines.append(String(localized: "[\(omitted) more lines not shown]", bundle: bundle)) }
        if let last { lines.append(text(last)) }
        if let error = report.readError { lines.append(ImportSQLSheet.scriptFailureMessage(error, bundle: bundle)) }
        if let error = report.transactionError { lines.append(writeFailureMessage(error, bundle: bundle)) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// What the sheet shows for a restore that threw. A password that
    /// cannot be handed to pg_restore is described in the app's language;
    /// BerryCore's own text is English only.
    nonisolated static func failureMessage(_ error: any Error, bundle: Bundle = berryModuleBundle) -> String {
        if let error = error as? ClientPasswordFileError {
            return ImportSQLSheet.passwordFileFailureMessage(error, bundle: bundle)
        }
        if case ExternalToolError.tunnelRefused(let name, let isBundled, _) = error {
            let wayOut = String(
                localized: "A dump in plain SQL can be restored through this tunnel, because BerryDB runs it itself.",
                bundle: bundle
            )
            return ImportSQLSheet.tunnelRefusal(tool: name, isBundled: isBundled, wayOut: wayOut, bundle: bundle)
        }
        return ImportSQLSheet.scriptFailureMessage(error, bundle: bundle)
    }
}
