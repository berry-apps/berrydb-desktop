import BerryDriverKit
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

    public init(plan: ExternalToolPlan, estimate: WriteEstimate?) {
        executable = plan.executable
        flags = SQLCLIImporter.notableFlags(in: SQLCLIImporter.buildArguments(
            for: plan.executable, fileURL: plan.fileURL, host: nil, port: nil, database: nil, user: nil,
            clean: plan.clean, skipOwnershipAndPrivileges: plan.skipOwnershipAndPrivileges,
            scriptOptions: plan.scriptOptions
        ))
        fileName = plan.fileURL.lastPathComponent
        byteCount = (try? plan.fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        destructive = flags.contains("--clean") || estimate?.isDestructive == true
        self.estimate = estimate
    }
}

/// One start of a client tool: what the process is given.
public struct ExternalToolCommand: Equatable, Sendable {
    public let executableURL: URL
    public let arguments: [String]
    public let environment: [String: String]
    /// The file the tool reads as its standard input; nil gives it none.
    public let standardInput: URL?
    /// Whether what the tool prints is kept. Left out for a tool that
    /// prints every query result, which can be as large as the script.
    public let capturesStandardOutput: Bool

    /// `environment` is kept without `SQLCLIImporter.passwordVariables`,
    /// so no start of a tool, whoever builds it, hands a password over in
    /// the environment.
    init(
        executableURL: URL, arguments: [String], environment: [String: String],
        standardInput: URL?, capturesStandardOutput: Bool
    ) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.environment = SQLCLIImporter.withoutPasswordVariables(environment)
        self.standardInput = standardInput
        self.capturesStandardOutput = capturesStandardOutput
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
        if let file = command.standardInput {
            let handle = try FileHandle(forReadingFrom: file)
            input = handle
            process.standardInput = handle
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        defer { try? input?.close() }

        // Both pipes are drained while the tool runs: a tool blocks once it
        // has written more than a pipe holds (64 KB) and nothing reads it.
        let errorRead = Task.detached {
            errorPipe.fileHandleForReading.readDataToEndOfFile()
        }
        let outputRead = Task.detached {
            capturesOutput ? outputPipe.fileHandleForReading.readDataToEndOfFile() : Data()
        }

        try process.run()
        process.waitUntilExit()

        return ExternalToolOutput(
            terminationStatus: process.terminationStatus,
            standardOutput: await outputRead.value,
            standardError: await errorRead.value
        )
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
    /// process.
    public static func approve(
        _ plan: ExternalToolPlan,
        on session: Session,
        presenter: (any WritePrompter)?,
        launcher: (any ExternalToolLauncher)? = nil,
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws -> ApprovedToolRun {
        if plan.scriptOptions.singleTransaction {
            // Refused before anything is asked, not after the name is typed.
            try SQLCLIImporter.checkSingleTransaction(for: plan.executable)
        }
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
        let run = ExternalToolRun(plan: plan, estimate: estimate)
        var script: ScriptEstimate?
        if case .script(let read)? = estimate { script = read }
        guard let authorization = await ProtectionGate.authorize(
            .externalTool(run, target: WriteTarget(session: session, script: script, startingIn: start)),
            policy: QueryService.policy(for: session), presenter: presenter
        ) else { throw DriverError.cancelled }
        return ApprovedToolRun(
            plan: plan, run: run, database: start, session: session, authorization: authorization,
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
    /// mysql and sqlite3 read the script from standard input; psql and
    /// pg_restore are given its path. Only a psql run that continues past
    /// errors prints a line the caller reads, with its query results sent
    /// to /dev/null; every other run prints results nobody reads.
    public func launch(_ invocation: CLIInvocation) async throws -> ExternalToolOutput {
        let readsFileFromInput = plan.executable == .mysql || plan.executable == .sqlite3
        // The file is this run's own when it is the standard input. psql
        // and pg_restore open the path in their arguments, which must be
        // the approved one.
        if !readsFileFromInput, !invocation.arguments.contains(plan.fileURL.path(percentEncoded: false)) {
            throw ExternalToolError.fileDiffers(approved: run.fileName)
        }
        if plan.executable == .mysql {
            let named = invocation.arguments.filter { $0.hasPrefix("--database=") }
            let approved = database.name.map { ["--database=\($0)"] } ?? []
            guard named == approved else { throw ExternalToolError.databaseDiffers }
        }
        let command = ExternalToolCommand(
            executableURL: plan.executableURL,
            arguments: invocation.arguments,
            environment: invocation.environment,
            standardInput: readsFileFromInput ? plan.fileURL : nil,
            capturesStandardOutput: plan.executable == .psql && !plan.scriptOptions.psqlStopsOnError
        )
        return try await ExternalToolGate.start(
            command, for: run, on: session, authorization: authorization, launcher: launcher
        )
    }

    /// Ends the approval: the tool cannot be started against it again.
    public func finish() {
        authorization.finish()
    }
}

extension ProtectionGate {
    /// What a client tool run asks for. On production the database name is
    /// typed for every run, whatever the estimate holds: an estimate that is
    /// empty, partial or missing lowers nothing. Where a chosen level asks
    /// before scripts, every run takes a click. Elsewhere the run asks what
    /// its statements would ask one by one in an in-process import, once,
    /// as far as the estimate read them: the soft deletion confirms are not
    /// asked, as for a script, so an UPDATE or DELETE without WHERE asks.
    /// An account drop or the end of a session in the estimate is asked for
    /// at every level as it would be by itself.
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
        let asking = asks(in: operations, policy: policy).filter {
            policy.asksBeforeScripts ? $0.isAskedByItself : !$0.reason.isSoftDataDeletion
        }
        if let level = combine(asking, target: target)?.level(target: target) { return level }
        return policy.asksBeforeScripts
            ? .confirm(.externalTool(tool: run.executable.binaryName, destructive: run.destructive)) : .safe
    }
}
