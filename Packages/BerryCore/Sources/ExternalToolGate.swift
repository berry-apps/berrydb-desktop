import BerryDriverKit
import BerryTunnel
import Foundation

/// One run of a client tool over a file, as a sheet asks for it: which tool,
/// which file, and the options that become the tool's flags.
public struct ExternalToolPlan: Equatable, Sendable {
    public let executable: CLIExecutable
    public let executableURL: URL
    public let fileURL: URL
    public let clean: Bool
    public let skipOwnershipAndPrivileges: Bool
    public let scriptOptions: CLIScriptOptions

    public init(
        executable: CLIExecutable,
        executableURL: URL,
        fileURL: URL,
        clean: Bool = false,
        skipOwnershipAndPrivileges: Bool = false,
        scriptOptions: CLIScriptOptions = CLIScriptOptions()
    ) {
        self.executable = executable
        self.executableURL = executableURL
        self.fileURL = fileURL
        self.clean = clean
        self.skipOwnershipAndPrivileges = skipOwnershipAndPrivileges
        self.scriptOptions = scriptOptions
    }
}

/// What a confirmation says about a client tool run, and what the approval
/// is given for: the tool, the flags that change what the run does, and the
/// file it reads.
public struct ExternalToolRun: Equatable, Sendable {
    public let executable: CLIExecutable
    /// The flags of `SQLCLIImporter.notableFlags(in:)` the tool will get.
    public let flags: [String]
    public let fileName: String
    public let byteCount: Int64?
    /// True when the flags make the tool drop objects before it restores
    /// them, or when the estimate found statements that remove objects or
    /// rows.
    public let destructive: Bool
    /// Nil when nothing could be counted, as for an archive that
    /// `pg_restore --list` could not read.
    public let estimate: WriteEstimate?
    /// What the script does that is asked about at every level, from the
    /// whole of it (`ClientScript.alwaysAsked`). Nil where nobody has read
    /// the file to its end.
    let alwaysAsked: Set<WriteEffect>?

    public init(plan: ExternalToolPlan, estimate: WriteEstimate?) {
        self.init(plan: plan, estimate: estimate, alwaysAsked: nil)
    }

    init(plan: ExternalToolPlan, estimate: WriteEstimate?, alwaysAsked: Set<WriteEffect>?) {
        self.alwaysAsked = alwaysAsked
        executable = plan.executable
        flags = SQLCLIImporter.notableFlags(in: SQLCLIImporter.buildArguments(
            for: plan.executable, fileURL: plan.fileURL, host: nil, port: nil, database: nil, user: nil,
            clean: plan.clean, skipOwnershipAndPrivileges: plan.skipOwnershipAndPrivileges,
            scriptOptions: plan.scriptOptions
        ))
        fileName = plan.fileURL.lastPathComponent
        let file = plan.fileURL.resolvingSymlinksInPath()
        byteCount = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        destructive = flags.contains("--clean") || estimate?.isDestructive == true
        self.estimate = estimate
    }
}

/// One start of a client tool: what the process is given.
public struct ExternalToolCommand: Equatable, Sendable {
    /// A script that the tool gets with some parts changed, and the key that
    /// commands of psql are written for.
    struct EditedInput: Equatable, Sendable {
        let script: ClientScript
        let key: String
    }

    public let executableURL: URL
    public let arguments: [String]
    public let environment: [String: String]
    /// The file the tool reads as its standard input; nil gives it none.
    public let standardInput: URL?
    /// The same file, where the tool does not get it as it is.
    let editedInput: EditedInput?
    /// Whether what the tool prints is kept. Left out for a tool that
    /// prints every query result, which can be as large as the script.
    public let capturesStandardOutput: Bool
    /// The port through the SSH tunnel that the started process may use.
    let tunnelPort: SSHToolPort?

    /// `environment` is kept without `SQLCLIImporter.passwordVariables`,
    /// so no start of a tool, whoever builds it, hands a password over in
    /// the environment.
    init(
        executableURL: URL, arguments: [String], environment: [String: String],
        standardInput: URL?, editedInput: EditedInput? = nil, capturesStandardOutput: Bool,
        tunnelPort: SSHToolPort? = nil
    ) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.environment = SQLCLIImporter.withoutPasswordVariables(environment)
        self.standardInput = standardInput
        self.editedInput = editedInput
        self.capturesStandardOutput = capturesStandardOutput
        self.tunnelPort = tunnelPort
    }
}

public struct ExternalToolOutput: Equatable, Sendable {
    public let terminationStatus: Int32
    public let standardOutput: Data
    public let standardError: Data

    public init(terminationStatus: Int32, standardOutput: Data = Data(), standardError: Data = Data()) {
        self.terminationStatus = terminationStatus
        self.standardOutput = standardOutput
        self.standardError = standardError
    }
}

/// Starts client tools and waits for them. The app has one, which runs a
/// process; tests pass their own to record what would have run.
public protocol ExternalToolLauncher: Sendable {
    func run(_ command: ExternalToolCommand) async throws -> ExternalToolOutput
}

struct ProcessToolLauncher: ExternalToolLauncher {
    func run(_ command: ExternalToolCommand) async throws -> ExternalToolOutput {
        let process = Process()
        process.executableURL = command.executableURL
        process.arguments = command.arguments
        process.environment = command.environment

        let outputPipe = Pipe()
        let capturesOutput = command.capturesStandardOutput
        process.standardOutput = capturesOutput ? outputPipe : FileHandle.nullDevice
        let errorPipe = Pipe()
        process.standardError = errorPipe

        var input: FileHandle?
        let inputPipe: Pipe? = command.editedInput == nil ? nil : Pipe()
        if let inputPipe {
            // Without it, writing to a tool that has ended would end the app
            // with SIGPIPE; see `ProcessMCPServerConnection`.
            _ = fcntl(inputPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            process.standardInput = inputPipe
        } else if let file = command.standardInput {
            let handle = try FileHandle(forReadingFrom: file)
            input = handle
            process.standardInput = handle
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        defer { try? input?.close() }

        // Both pipes are drained while the tool runs: a tool blocks once it
        // has written more than a pipe holds (64 KB) and nothing reads it.
        let errorRead = Task {
            await Self.blocking { errorPipe.fileHandleForReading.readDataToEndOfFile() }
        }
        let outputRead = Task {
            await Self.blocking { capturesOutput ? outputPipe.fileHandleForReading.readDataToEndOfFile() : Data() }
        }

        await command.tunnelPort?.prepare()
        var inputWrite: Task<Result<Void, any Error>, Never>?
        try await withCheckedThrowingContinuation { (exit: CheckedContinuation<Void, any Error>) in
            process.terminationHandler = { _ in exit.resume() }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                // Nothing else ends the two reads.
                try? errorPipe.fileHandleForWriting.close()
                try? outputPipe.fileHandleForWriting.close()
                exit.resume(throwing: error)
                return
            }
            command.tunnelPort?.admit(process.processIdentifier)
            guard let inputPipe, let edited = command.editedInput else { return }
            // Held open here, it would keep the writer waiting for a tool
            // that has ended.
            try? inputPipe.fileHandleForReading.close()
            inputWrite = Task {
                await Self.blocking {
                    defer { try? inputPipe.fileHandleForWriting.close() }
                    return Result { try edited.script.write(to: inputPipe.fileHandleForWriting, key: edited.key) }
                }
            }
        }
        // A tool that stops at an error leaves the rest unread and says why
        // itself. One that ends well was given the whole file, or the file
        // could not be read to its end and only a part of it ran.
        if let written = await inputWrite?.value, process.terminationStatus == 0 { try written.get() }

        return ExternalToolOutput(
            terminationStatus: process.terminationStatus,
            standardOutput: await outputRead.value,
            standardError: await errorRead.value
        )
    }

    /// Runs `work`, which waits for the tool, on a thread that may wait. Tasks
    /// share as many threads as the Mac has cores: with that many tools at
    /// once, none would be left to read and write their pipes.
    private static func blocking<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }
}

/// Why a client tool was not started although its run was approved.
public enum ExternalToolError: Error, Equatable, LocalizedError {
    /// The arguments built for the tool carry other flags than the ones the
    /// approval showed.
    case flagsDiffer(approved: [String], built: [String])
    /// The arguments built for a tool that opens its file itself do not
    /// name the file the approval showed.
    case fileDiffers(approved: String)
    /// The connection asks for more since the run was approved.
    case strictnessRaised
    /// The mysql program is told the database it starts in, and the one that
    /// the connection is in is not known.
    case databaseUnknown
    /// The arguments built for the mysql program name another database than
    /// the approval did.
    case databaseDiffers
    /// The script holds a command of the program itself, such as `\!` of
    /// psql, which is no SQL.
    case clientCommand(String, of: CLIExecutable, line: Int)
    /// The script holds a statement that the program refuses with the
    /// arguments it is given, see `SQLCLIImporter.buildArguments`.
    case clientStatement(String, of: CLIExecutable, line: Int)
    /// A `USE` of a script for mysql has no delimiter at its end, so the next
    /// line would be read as part of it.
    case unendedUse(line: Int)
    /// The script was changed after it had been read for such commands.
    case scriptChanged
    /// This psql has no `\restrict`, see `SQLCLIImporter.buildArguments`.
    case psqlTooOld
    /// The tool failed, and its connections to the SSH tunnel were refused
    /// because macOS did not show that they were its own. `output` is what
    /// the tool itself printed.
    case tunnelRefused(tool: String, isBundled: Bool, output: String)

    public var errorDescription: String? {
        switch self {
        case .flagsDiffer(let approved, let built):
            "The tool was not started: it would run with \(built.joined(separator: " ")), and the run was approved with \(approved.joined(separator: " "))."
        case .fileDiffers(let approved):
            "The tool was not started: it would not read \(approved), the file the run was approved for."
        case .strictnessRaised:
            "The tool was not started: the settings of the connection became stricter after the run was approved. Start it again to be asked under them."
        case .databaseUnknown:
            "mysql was not started: the current database of the connection is not known. Choose the database again first."
        case .databaseDiffers:
            "mysql was not started: it would run in another database than the one the run was approved for."
        case .clientCommand(let command, let executable, let line):
            "Line \(line): \(command) is a command of the program \(executable.binaryName), not SQL, and is not run from a file. Nothing was run. Remove the line, or run the file with \(executable.binaryName) in Terminal if you trust it."
        case .clientStatement(let statement, let executable, let line):
            "Line \(line): \(executable.binaryName) does not run \(statement) here. Nothing was run. Remove the line, or import without the command-line client."
        case .unendedUse(let line):
            "Line \(line): this USE has no ; at its end, so mysql would read the next line as part of it. Nothing was run. Add the ; and start the import again."
        case .scriptChanged:
            "The file was changed while it was being checked. Nothing was run. Start the import again."
        case .psqlTooOld:
            "This psql cannot switch off its own commands. Nothing was run. Install version 18, 17.6, 16.10, 15.14, 14.19, 13.22 or a later one."
        case .tunnelRefused(let tool, _, let output):
            "\(tool) could not use the SSH tunnel: macOS did not show that \(tool) itself made the connection, so BerryDB closed it. \(output)"
        }
    }
}

/// The only way a client tool is started on a session's database. A tool
/// reads its file and sends the statements itself, so nothing it sends
/// passes through `QueryService`; the run is approved as a whole before the
/// process exists, and the process is started only against that approval.
public enum ExternalToolGate {
    /// Counts what the run of `plan` would do, asks for it through
    /// `presenter` under the session's policy, and returns the approved run.
    /// Throws `DriverError.cancelled` when refused; no tool has then been
    /// given the connection's address or credentials.
    ///
    /// The estimate is made first because it is part of the question. For a
    /// script it reads the file in this process. For an archive it runs the
    /// same pg_restore with `--list`, which prints the table of contents and
    /// connects to nothing; see `PGRestoreListing.command`.
    ///
    /// `launcher` starts the tool; nil is the app's own, which runs a
    /// process. `onChecked` is called once the file has been read and before
    /// the question. Until then a cancelled task ends the run.
    public static func approve(
        _ plan: ExternalToolPlan,
        on session: Session,
        presenter: (any WritePrompter)?,
        launcher: (any ExternalToolLauncher)? = nil,
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        onChecked: @MainActor @Sendable () -> Void = {}
    ) async throws -> ApprovedToolRun {
        if plan.scriptOptions.singleTransaction {
            // Refused before anything is asked, not after the name is typed.
            try SQLCLIImporter.checkSingleTransaction(for: plan.executable)
        }
        // Read before the question, so nobody approves a file that is then
        // refused.
        let script = try ClientScript(reading: plan.fileURL, for: plan.executable)
        await onChecked()
        try Task.checkCancellation()
        // Read once, so that the question and the program are given the same
        // one, also when the connection moves in between.
        let start = try await startingDatabase(of: plan.executable, on: session)
        let launcher = launcher ?? ProcessToolLauncher()
        let estimate: WriteEstimate?
        switch plan.executable {
        case .pg_restore:
            estimate = await PGRestoreListing.estimate(
                of: plan.fileURL, executableURL: plan.executableURL, dropsObjectsFirst: plan.clean,
                inheritedEnvironment: inheritedEnvironment, launcher: launcher
            ).map(WriteEstimate.archive)
        case .psql, .mysql, .sqlite3:
            estimate = .script(await SQLScriptPrescan.estimate(of: plan.fileURL, driver: session.config.driver))
        }
        let run = ExternalToolRun(
            plan: plan, estimate: estimate, alwaysAsked: plan.executable == .pg_restore ? nil : script.alwaysAsked
        )
        var scriptEstimate: ScriptEstimate?
        if case .script(let read)? = estimate { scriptEstimate = read }
        guard let authorization = await ProtectionGate.authorize(
            .externalTool(run, target: WriteTarget(session: session, script: scriptEstimate, startingIn: start)),
            policy: QueryService.policy(for: session), presenter: presenter
        ) else { throw DriverError.cancelled }
        return ApprovedToolRun(
            plan: plan, run: run, database: start, script: script, session: session, authorization: authorization,
            launcher: launcher, inheritedEnvironment: inheritedEnvironment
        )
    }

    /// The database that the run starts in. The mysql program has to be told
    /// it, so the server is asked where the connection does not know. Throws
    /// when it stays unknown.
    private static func startingDatabase(of executable: CLIExecutable, on session: Session) async throws -> StatementDatabase {
        let start = StatementDatabase.next(on: session)
        guard executable == .mysql, start == .unknown else { return start }
        guard let connection = session.connection as? any DatabaseSwitching else { throw ExternalToolError.databaseUnknown }
        do {
            guard let name = try await connection.currentDatabase() else { return StatementDatabase.none }
            return .named(name)
        } catch {
            throw ExternalToolError.databaseUnknown
        }
    }

    /// Starts `command` for `run` on `session`. Refused with
    /// `DriverError.cancelled` unless `authorization` is the gate's approval
    /// of exactly this run on that session and has not finished: an
    /// approval of statements or of a script starts no tool. Refused as well
    /// when the command's flags are not the approved ones, and when the
    /// connection became stricter while the question was on the screen.
    static func start(
        _ command: ExternalToolCommand, for run: ExternalToolRun, on session: Session,
        authorization: WriteAuthorization, launcher: any ExternalToolLauncher
    ) async throws -> ExternalToolOutput {
        guard authorization.permits(run, sessionID: session.id) else { throw DriverError.cancelled }
        let policy = QueryService.policy(for: session)
        guard !policy.protection.isReadOnly else { throw DriverError.refusedReadOnly(.file) }
        guard policy.isMet(by: authorization.policy) else { throw ExternalToolError.strictnessRaised }
        let built = SQLCLIImporter.notableFlags(in: command.arguments)
        guard built == run.flags else { throw ExternalToolError.flagsDiffer(approved: run.flags, built: built) }
        return try await launcher.run(command)
    }
}

/// A client tool run the gate approved, and the one place that starts it.
/// The initializer is internal to this module, as `WriteAuthorization`'s is,
/// so no other target can make one without asking.
public struct ApprovedToolRun: Sendable {
    public let plan: ExternalToolPlan
    public let run: ExternalToolRun
    /// Where the approved run starts, for the arguments of the mysql program.
    public let database: StatementDatabase
    let script: ClientScript
    let session: Session
    let authorization: WriteAuthorization
    let launcher: any ExternalToolLauncher
    let inheritedEnvironment: [String: String]

    /// Which client the plan's `mysql` binary is; nil for the other tools
    /// and for a client that is not recognised. Asked only once the run is
    /// approved, so a refused import starts no process at all.
    public func mysqlClient() async throws -> MySQLClientFlavor? {
        guard plan.executable == .mysql else { return nil }
        return try await MySQLClientFlavor.detect(
            executable: plan.executableURL, launcher: launcher, environment: inheritedEnvironment
        )
    }

    /// Starts the tool with `invocation`, the arguments and environment
    /// built for this session, and returns what it printed once it exits.
    /// Refused when the arguments name another file, for mysql another
    /// database, or carry other flags than the approval showed.
    /// psql, mysql and sqlite3 read the script from standard input;
    /// pg_restore is given its path. Only a psql run that continues past
    /// errors prints a line the caller reads, with its query results sent
    /// to /dev/null; every other run prints results nobody reads.
    public func launch(_ invocation: CLIInvocation) async throws -> ExternalToolOutput {
        let readsFileFromInput = plan.executable != .pg_restore
        // The file is this run's own when it is the standard input.
        // pg_restore opens the path in its arguments, which must be the
        // approved one.
        if !readsFileFromInput, !invocation.arguments.contains(plan.fileURL.path(percentEncoded: false)) {
            throw ExternalToolError.fileDiffers(approved: run.fileName)
        }
        if plan.executable == .mysql {
            let named = invocation.arguments.filter { $0.hasPrefix("--database=") }
            let approved = database.name.map { ["--database=\($0)"] } ?? []
            guard named == approved else { throw ExternalToolError.databaseDiffers }
        }
        guard script.isUnchanged else { throw ExternalToolError.scriptChanged }
        // Only psql is given commands of its own, and with them the key.
        var edited: ExternalToolCommand.EditedInput? = script.edits.isEmpty ? nil : .init(script: script, key: "")
        if plan.executable == .psql {
            // Arguments without the key would run the commands in the file.
            guard let key = SQLCLIImporter.scriptKey(in: invocation.arguments) else {
                throw ExternalToolError.fileDiffers(approved: run.fileName)
            }
            if edited != nil { edited = .init(script: script, key: key) }
        }
        let command = ExternalToolCommand(
            executableURL: plan.executableURL,
            arguments: invocation.arguments,
            environment: invocation.environment,
            standardInput: readsFileFromInput ? plan.fileURL : nil,
            editedInput: edited,
            capturesStandardOutput: plan.executable == .psql && !plan.scriptOptions.psqlStopsOnError,
            tunnelPort: invocation.tunnelPort
        )
        defer { invocation.tunnelPort?.close() }
        let output = try await ExternalToolGate.start(
            command, for: run, on: session, authorization: authorization, launcher: launcher
        )
        if output.terminationStatus != 0, invocation.tunnelPort?.refusedEveryConnection == true {
            throw ExternalToolError.tunnelRefused(
                tool: plan.executable.binaryName, isBundled: SQLCLIImporter.isBundled(plan.executableURL),
                output: String(decoding: output.standardError, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if plan.executable == .psql, SQLCLIImporter.lacksRestrictedMode(output) { throw ExternalToolError.psqlTooOld }
        return output
    }

    /// Ends the approval: the tool cannot be started against it again.
    public func finish() {
        authorization.finish()
    }
}

extension ProtectionGate {
    /// What a client tool run asks for. On production the database name is
    /// typed for every run, whatever the estimate holds: an estimate that is
    /// empty, partial or missing lowers nothing. Elsewhere the run asks what
    /// its statements would ask one by one in an in-process import, once,
    /// as far as the estimate read them: the soft deletion confirms are not
    /// asked, as for a script, so an UPDATE or DELETE without WHERE asks.
    /// A script takes a click when they ask nothing, because another program
    /// than this app runs it. At the level "never" it takes none once the
    /// whole file was read, since the program's own commands are switched
    /// off. pg_restore, which the sheet for archives always uses, takes a
    /// click where a level asks before scripts. An account drop or the end of
    /// a session is asked for at every level as it would be by itself.
    static func level(for run: ExternalToolRun, policy: ProtectionPolicy, target: WriteTarget) -> DangerLevel {
        if policy.isProduction {
            return .typedConfirm(
                objectName: target.confirmationName,
                reason: .externalToolOnProduction(tool: run.executable.binaryName, destructive: run.destructive)
            )
        }
        var operations: [ClassifiedOperation] = []
        if case .script(let script)? = run.estimate {
            operations = script.effects.map { ClassifiedOperation(effect: $0.effect, display: "") }
        }
        operations += (run.alwaysAsked ?? []).map { ClassifiedOperation(effect: $0, display: "") }
        let asking = asks(in: operations, policy: policy).filter {
            policy.asksBeforeScripts ? $0.isAskedByItself : !$0.reason.isSoftDataDeletion
        }
        if let level = combine(asking, target: target)?.level(target: target) { return level }
        let runsLikeAScript = run.executable == .pg_restore
            || (run.alwaysAsked != nil && policy.protection.confirmation == .never)
        return policy.asksBeforeScripts || !runsLikeAScript
            ? .confirm(.externalTool(tool: run.executable.binaryName, destructive: run.destructive)) : .safe
    }
}
