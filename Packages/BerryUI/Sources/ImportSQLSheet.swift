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
}

public struct ImportSQLSheet: View {
    let session: Session
    var onDismiss: () -> Void
    var onSuccess: (() -> Void)?

    @State private var selectedFileURL: URL?
    @State private var options = ImportSQLOptions()
    @State private var isRunning = false
    @State private var executedCount = 0
    @State private var failureCount = 0
    @State private var errorMessage: String?
    @State private var progressMessage: String?
    @State private var isFinished = false
    /// The client found on this machine for the session's database, if any.
    /// A sandboxed build cannot run the clients Homebrew installs, so it
    /// finds no mysql client; the option is shown only for a client that was
    /// found, instead of being shown and then silently ignored.
    @State private var cliClient: (executable: CLIExecutable, url: URL)?

    public init(session: Session, initialFileURL: URL? = nil, onDismiss: @escaping () -> Void, onSuccess: (() -> Void)? = nil) {
        self.session = session
        self._selectedFileURL = State(initialValue: initialFileURL)
        self.onDismiss = onDismiss
        self.onSuccess = onSuccess
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(L("Import SQL File"), systemImage: "arrow.down.doc").font(.headline)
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
                Toggle(L("Wrap in single transaction"), isOn: $options.wrapInTransaction)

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
                Button(L("Cancel"), action: onDismiss)
                    .disabled(isRunning)
                Button(isFinished ? L("Done") : L("Import"), action: isFinished ? onDismiss : startImport)
                    .buttonStyle(.borderedProminent)
                    .disabled(selectedFileURL == nil || isRunning)
            }
            .padding(12)
        }
        .frame(width: 520, height: 360)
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
        if case CLIScriptOptionError.singleTransactionUnsupported(let executable) = error {
            let name = executable.binaryName
            let wrap = String(localized: "Wrap in single transaction", bundle: bundle)
            let useCLI = String(format: String(localized: "Import with %@", bundle: bundle), name)
            return String(
                localized: "\(name) cannot run the import inside a single transaction. Turn off \"\(wrap)\", or turn off \"\(useCLI)\" to import without the command-line client.",
                bundle: bundle
            )
        }
        return cappedCLIError(error.localizedDescription, bundle: bundle)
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
        panel.allowedContentTypes = [UTType(filenameExtension: "sql")].compactMap(\.self)
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK {
            selectedFileURL = panel.url
        }
    }

    private func runCLIImport(fileURL: URL, executable: CLIExecutable, exeURL: URL) async throws {
        let session = session
        let scriptOptions = options.cliScriptOptions
        try await Task.detached {
            // Off the main actor: exporting the keychain's roots reads every
            // trusted certificate, and identifying the mysql client runs it.
            let mysqlClient = executable == .mysql ? try MySQLClientFlavor.detect(executable: exeURL) : nil
            let invocation = try session.cliInvocation(
                for: executable,
                fileURL: fileURL,
                mysqlClient: mysqlClient,
                inheritedEnvironment: ProcessInfo.processInfo.environment,
                scriptOptions: scriptOptions
            )
            defer { invocation.removeTemporaryFiles() }
            let process = Process()
            process.executableURL = exeURL
            process.arguments = invocation.arguments
            process.environment = invocation.environment

            // Only a psql run that continues past errors prints the line
            // scriptFailure reads, and its query results go to /dev/null.
            // Every other run prints query results the import does not
            // read, which can be as large as the script.
            let readsOutput = executable == .psql && !scriptOptions.psqlStopsOnError
            let outputPipe = Pipe()
            process.standardOutput = readsOutput ? outputPipe : FileHandle.nullDevice

            let errorPipe = Pipe()
            process.standardError = errorPipe

            var stdinFileHandle: FileHandle?
            if executable == .mysql || executable == .sqlite3 {
                let handle = try FileHandle(forReadingFrom: fileURL)
                stdinFileHandle = handle
                process.standardInput = handle
            } else {
                process.standardInput = FileHandle.nullDevice
            }
            defer { try? stdinFileHandle?.close() }

            // Concurrently drain both pipes to prevent pipe buffer deadlock (>64KB output)
            let errorReadTask = Task.detached {
                errorPipe.fileHandleForReading.readDataToEndOfFile()
            }
            let outputReadTask = Task.detached {
                readsOutput ? outputPipe.fileHandleForReading.readDataToEndOfFile() : Data()
            }

            try process.run()
            process.waitUntilExit()

            let errorData = await errorReadTask.value
            let outputData = await outputReadTask.value

            if let failure = SQLCLIImporter.scriptFailure(
                for: executable,
                scriptOptions: scriptOptions,
                terminationStatus: process.terminationStatus,
                standardOutput: String(decoding: outputData, as: UTF8.self),
                standardError: String(decoding: errorData, as: UTF8.self)
            ) {
                throw NSError(
                    domain: "SQLCLIImporter",
                    code: Int(process.terminationStatus),
                    userInfo: [NSLocalizedDescriptionKey: failure]
                )
            }
        }.value
    }

    private func startImport() {
        guard let fileURL = selectedFileURL else { return }
        isRunning = true
        errorMessage = nil
        progressMessage = nil
        executedCount = 0
        failureCount = 0

        Task {
            if let inspection = try? DumpInspector.inspect(url: fileURL), inspection.format == .gzippedSQL {
                await MainActor.run {
                    errorMessage = L("Gzip-compressed SQL files (.sql.gz) must be decompressed before importing.")
                    isRunning = false
                    isFinished = true
                }
                return
            }

            if options.useCLIIfAvailable, let (cliExe, exeURL) = cliClient {
                await MainActor.run {
                    progressMessage = String(format: L("Importing via %@…"), cliExe.binaryName)
                }
                do {
                    try await runCLIImport(fileURL: fileURL, executable: cliExe, exeURL: exeURL)
                    await MainActor.run {
                        executedCount = 1
                        progressMessage = nil
                        isRunning = false
                        isFinished = true
                        onSuccess?()
                    }
                } catch {
                    await MainActor.run {
                        failureCount = 1
                        errorMessage = Self.cliFailureMessage(error)
                        progressMessage = nil
                        isRunning = false
                        isFinished = true
                    }
                }
                return
            }

            var transactionStarted = false
            var fatalErrorEncountered = false
            var localExecuted = 0
            var localFailed = 0

            do {
                if options.wrapInTransaction {
                    for try await _ in QueryService.execute(session.dialect.beginTransactionSQL(), on: session, autoLimit: nil, recordHistory: false, dangerPreconfirmed: true) {}
                    transactionStarted = true
                }

                for try await stmt in SQLStreamReader.statements(from: fileURL, syntax: .init(driver: session.config.driver)) {
                    do {
                        for try await _ in QueryService.execute(stmt.sql, on: session, autoLimit: nil, recordHistory: false, dangerPreconfirmed: true) {}
                        localExecuted += 1
                        if localExecuted % 50 == 0 {
                            let count = localExecuted
                            await MainActor.run { executedCount = count }
                        }
                    } catch {
                        localFailed += 1
                        let count = localExecuted
                        let fails = localFailed
                        let errDesc = Self.failureMessage(error.localizedDescription, line: stmt.lineNumber)
                        await MainActor.run {
                            executedCount = count
                            failureCount = fails
                            if options.stopOnError || errorMessage == nil {
                                errorMessage = errDesc
                            }
                        }
                        if options.stopOnError {
                            fatalErrorEncountered = true
                            break
                        }
                    }
                }

                let finalExecuted = localExecuted
                let finalFailed = localFailed
                await MainActor.run {
                    executedCount = finalExecuted
                    failureCount = finalFailed
                }

                if options.wrapInTransaction && transactionStarted {
                    if fatalErrorEncountered || localFailed > 0 {
                        do {
                            for try await _ in QueryService.execute("ROLLBACK;", on: session, autoLimit: nil, recordHistory: false, dangerPreconfirmed: true) {}
                        } catch {}
                    } else {
                        for try await _ in QueryService.execute("COMMIT;", on: session, autoLimit: nil, recordHistory: false, dangerPreconfirmed: true) {}
                    }
                }
            } catch {
                await MainActor.run { errorMessage = error.localizedDescription }
                if options.wrapInTransaction && transactionStarted {
                    do {
                        for try await _ in QueryService.execute("ROLLBACK;", on: session, autoLimit: nil, recordHistory: false, dangerPreconfirmed: true) {}
                    } catch {}
                }
            }

            await MainActor.run {
                isRunning = false
                isFinished = true
                if !fatalErrorEncountered && errorMessage == nil {
                    onSuccess?()
                }
            }
        }
    }
}
