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
    var onDismiss: () -> Void
    var onSuccess: (() -> Void)?

    @State private var fileURL: URL?
    @State private var state = RestoreDumpState()
    @State private var isRestoring = false
    @State private var confirmDanger = false
    @State private var statusMessage: String?
    @State private var isFinished = false
    @State private var finishedWithWarnings = false
    @State private var restoreLog: String?

    public init(session: Session?, dataSourceSession: DataSourceSession?, onDismiss: @escaping () -> Void, onSuccess: (() -> Void)? = nil) {
        self.session = session
        self.dataSourceSession = dataSourceSession
        self.onDismiss = onDismiss
        self.onSuccess = onSuccess
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(L("Restore Database from Dump"), systemImage: "arrow.counterclockwise.circle").font(.headline)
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
                    }
                }

                Toggle(L("Drop / Clean existing objects before restore"), isOn: $state.cleanBeforeRestore)
                    .disabled(isRestoring)

                // Only pg_restore can leave out ownership and grants; a plain
                // SQL script runs its statements as written.
                if state.inspectionResult?.format == .postgresCustomDump {
                    Toggle(isOn: $state.skipOwnershipAndPrivileges) {
                        Text(L("Skip original owners and privileges"))
                        Text(L("Restored objects belong to the connecting user. Turn off to keep the dump's owners and grants when this server has the same roles."))
                    }
                    .disabled(isRestoring)
                }

                Toggle(L("I understand this operation will overwrite existing database data"), isOn: $confirmDanger)
                    .disabled(isRestoring)
                    .foregroundStyle(.red)
            }
            .padding(16)

            if isRestoring || isFinished || statusMessage != nil {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        if isRestoring { ProgressView().controlSize(.small) }
                        Text(statusMessage ?? (isRestoring ? L("Restoring…") : L("Restore complete")))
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
                    .disabled(!isFinished && (fileURL == nil || !confirmDanger || isRestoring))
            }
            .padding(12)
        }
        .connectionWaitBanner(session)
        .frame(width: 540, height: restoreLog == nil ? 380 : 520)
    }

    private var statusColor: Color {
        if isRestoring || statusMessage == nil { return .primary }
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

    private func pickFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            fileURL = url
            state.inspectionResult = nil
            statusMessage = nil
            do {
                state.inspectionResult = try DumpInspector.inspect(url: url)
            } catch {
                statusMessage = error.localizedDescription
            }
        }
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
        ) { _ in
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

    private func startRestore() {
        guard let url = fileURL else { return }
        // Read once: the toggles stay on screen while the approval is asked.
        let clean = state.cleanBeforeRestore
        let skipOwnershipAndPrivileges = state.skipOwnershipAndPrivileges
        isRestoring = true
        finishedWithWarnings = false
        restoreLog = nil
        statusMessage = L("Starting restore…")

        Task {
            do {
                if let inspection = try? DumpInspector.inspect(url: url), inspection.format == .gzippedSQL {
                    throw NSError(
                        domain: "RestoreDumpSheet",
                        code: 5,
                        userInfo: [NSLocalizedDescriptionKey: L("Gzip-compressed SQL files (.sql.gz) must be decompressed before restoring.")]
                    )
                }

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
                        let byteCount = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                        guard let authorization = await QueryService.authorizeScript(
                            named: url.lastPathComponent, byteCount: byteCount, file: url, on: session
                        ) else { throw DriverError.cancelled }
                        defer { authorization.finish() }
                        let count = try await Self.run(url, on: session, authorization: authorization)
                        await MainActor.run {
                            statusMessage = String(format: L("Restore completed successfully: %d statement(s) executed."), count)
                            isRestoring = false
                            isFinished = true
                            onSuccess?()
                        }
                    }
                } else if let ds = dataSourceSession {
                    if state.inspectionResult?.format != .berryBundle && state.inspectionResult?.format != .unknown && state.inspectionResult != nil {
                        throw NSError(
                            domain: "RestoreDumpSheet",
                            code: 3,
                            userInfo: [NSLocalizedDescriptionKey: L("SQL dumps cannot be restored into a NoSQL/vector connection.")]
                        )
                    }
                    let result = try await DataSourceBackupService.restore(session: ds, from: url)
                    await MainActor.run {
                        if result.failed == 0 {
                            statusMessage = String(format: L("Restore completed successfully: %d document(s) across %d collection(s)."), result.documents, result.collections)
                        } else {
                            // Shown as the pg_restore path shows statements
                            // it skipped: a warning, with the reasons in the
                            // log below it.
                            statusMessage = DataSourceBackupService.headline(of: result)
                            restoreLog = result.failures.joined(separator: "\n")
                            finishedWithWarnings = true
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
                    isRestoring = false
                }
            }
        }
    }

    /// Runs the script up to its first failure and returns the number of
    /// statements. The session keeps no setting of a backup either way.
    nonisolated static func run(_ url: URL, on session: Session, authorization: WriteAuthorization) async throws -> Int {
        var settings = RestoredSettings(for: session)
        var count = 0
        do {
            for try await statement in SQLStreamReader.statements(from: url, syntax: .init(driver: session.config.driver)) {
                for try await _ in QueryService.execute(
                    statement.sql, on: session, autoLimit: nil, recordHistory: false, authorization: authorization
                ) {}
                settings.didRun(statement.sql)
                count += 1
            }
        } catch {
            await settings.putBack(on: session, authorization: authorization)
            throw error
        }
        await settings.putBack(on: session, authorization: authorization)
        return count
    }

    /// What the sheet shows for a restore that threw. A password that
    /// cannot be handed to pg_restore is described in the app's language;
    /// BerryCore's own text is English only.
    nonisolated static func failureMessage(_ error: any Error, bundle: Bundle = berryModuleBundle) -> String {
        if let error = error as? ClientPasswordFileError {
            return ImportSQLSheet.passwordFileFailureMessage(error, bundle: bundle)
        }
        return error.localizedDescription
    }
}
