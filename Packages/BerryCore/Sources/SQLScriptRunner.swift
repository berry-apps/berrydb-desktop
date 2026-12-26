import BerryDriverKit
import Foundation

/// Runs a SQL file on a session, statement by statement: a backup of this
/// app, a dump of another tool, or a script. It is the only place that does,
/// so every way to restore or import a file reads it by the same rules, asks
/// about it once, and says the same about where it stopped.
///
/// The file is read as it runs and never held whole.
public enum SQLScriptRunner {
    public struct Options: Sendable, Equatable {
        /// Off, a failed statement is passed over and the rest of the file
        /// runs, unless the connection was lost.
        public var stopOnError: Bool
        /// Runs the file as one transaction where the session has them, and
        /// undoes it when a statement failed.
        public var wrapInTransaction: Bool
        /// Runs nothing while a transaction is open on the session. The file
        /// would become part of it, and rolling it back later would undo a
        /// restore that was reported as complete.
        public var refusesOpenTransaction: Bool

        public init(stopOnError: Bool = true, wrapInTransaction: Bool = false, refusesOpenTransaction: Bool = false) {
            self.stopOnError = stopOnError
            self.wrapInTransaction = wrapInTransaction
            self.refusesOpenTransaction = refusesOpenTransaction
        }

        /// How a backup is restored unless the user chooses otherwise. MySQL
        /// and MariaDB save at each CREATE, so a transaction there would
        /// promise what it cannot do.
        public static func restore(on session: Session) -> Options {
            Options(
                wrapInTransaction: session.supportsTransactions && session.dialect.transactions.ddl != .implicitCommit,
                refusesOpenTransaction: true
            )
        }
    }

    public struct Failure: Sendable {
        /// The line of the file the statement starts on.
        public let line: Int
        public let error: any Error
    }

    /// What has run so far, and how it ended.
    public struct Report: Sendable {
        public var succeeded = 0
        public var failed = 0
        /// The first statements that failed, at most
        /// `TransactionScope.reportedFailures`.
        public var failures: [Failure] = []
        /// The first COMMIT of the file's own that saved nothing. It follows
        /// the failure that caused it.
        public var refusedCommit: Failure?
        /// The failed statement that ended the run. The rest of the file did
        /// not run.
        public var stoppedBy: Failure?
        /// The rest of the file could not be read, or cannot be run safely.
        public var readError: (any Error)?
        /// The transaction around the run could not be opened or ended.
        public var transactionError: (any Error)?
        /// Whether the statements were saved or undone together. During the
        /// run, whether stopping it would undo the ones so far.
        public var isAtomic = false
        /// How many of those that succeeded are still applied; nil when that
        /// cannot be told, as after a lost connection.
        public var kept: Int? = 0
        /// The line on which the last statement starts that the server said
        /// it ran.
        public var lastLine: Int?
        /// How much of the text has been run, and its length.
        public var bytesRun = 0
        public var byteCount = 0

        public var isComplete: Bool {
            failed == 0 && reachedEnd
        }

        /// The connection was lost on the way. What the file had set up went
        /// with it, so the rest was not run on a new one.
        public var lostConnection: Bool { stoppedBy?.error.endsWithConnection == true }

        /// The run reached the end of the file, with or without failures on
        /// the way.
        public var reachedEnd: Bool {
            if stoppedBy != nil { return false }
            if readError != nil { return false }
            return transactionError == nil
        }
    }

    /// Runs the file at `url`. `onProgress` gets the report so far every 50
    /// statements, after each failure, when `isAtomic` changes, and once the
    /// file has run, before the transaction ends.
    ///
    /// A file that can say whether it is whole is read to its end first, and
    /// `onCheck` gets how much of that is done, from 0 to 1.
    ///
    /// Throws when nothing was run: `BackupFileError` for a backup that is not
    /// complete, damaged or not for this engine, `OpenTransactionRefusal`,
    /// `DriverError.cancelled` when the user did not approve the run, which
    /// they are asked once for the whole file, and `DriverError.notSent` when
    /// the connection was lost while they were asked.
    public static func run(
        _ url: URL, on session: Session, options: Options,
        presenter: (any WritePrompter)? = QueryService.writePrompter,
        isolation: isolated (any Actor)? = #isolation,
        onProgress: (Report) -> Void = { _ in },
        onCheck: @Sendable (Double) -> Void = { _ in }
    ) async throws -> Report {
        try BackupFileHeader.check(url, for: session.config.driver)
        if options.refusesOpenTransaction, await session.hasOpenTransaction() { throw OpenTransactionRefusal.openedElsewhere }
        let byteCount = try await BackupCheck.beforeRestore(url, progress: onCheck)
        // The names in a file depend on the settings of the connection.
        let connection = session.tieRun()
        defer { connection.end() }
        guard let authorization = await QueryService.authorizeScript(
            named: url.lastPathComponent, byteCount: Int64(byteCount), file: url, on: session, presenter: presenter
        ) else { throw DriverError.cancelled }
        defer { authorization.finish() }
        // The question can have been open for long.
        if options.refusesOpenTransaction, await session.hasOpenTransaction() { throw OpenTransactionRefusal.openedElsewhere }
        try connection.requirePresent()

        let isWrapped = options.wrapInTransaction && session.supportsTransactions
        let scope = TransactionScope.Options(
            opensTransaction: isWrapped, continueOnError: !options.stopOnError,
            recordHistory: false, authorization: authorization, work: .script
        )
        var report = Report()
        report.byteCount = byteCount
        var settings = RestoredSettings(for: session)
        // Whether the file ran to its end with everything still in the
        // scope's transaction. A scope that throws after that has rolled the
        // transaction back.
        var endedInTransaction = false
        do {
            let outcome = try await TransactionScope.run(on: session, options: scope) { runner -> (Void, TransactionScope.End) in
                _ = isolation
                do {
                    let statements = SQLStreamReader.statements(from: url, syntax: .init(driver: session.config.driver))
                    for try await statement in statements {
                        do {
                            if let failure = try await runner.run(statement.sql, line: statement.lineNumber) {
                                report.add(Failure(line: statement.lineNumber, error: failure.error))
                                onProgress(report)
                            } else {
                                settings.didRun(statement.sql)
                                report.succeeded += 1
                                report.lastLine = statement.lineNumber
                                report.bytesRun = statement.byteOffset + statement.sql.utf8.count
                                let isAtomic = await runner.isAtomic
                                if report.succeeded % 50 == 0 || isAtomic != report.isAtomic {
                                    report.isAtomic = isAtomic
                                    onProgress(report)
                                }
                            }
                        } catch {
                            let failure = Failure(line: statement.lineNumber, error: error)
                            report.add(failure)
                            report.stoppedBy = failure
                            break
                        }
                    }
                } catch {
                    report.readError = error
                }
                onProgress(report)
                endedInTransaction = await runner.isAtomic
                return ((), report.isComplete ? .commit : .rollback)
            }
            report.isAtomic = outcome.isAtomic
            report.kept = outcome.kept
        } catch {
            report.transactionError = error
            report.isAtomic = endedInTransaction
            report.kept = switch error {
            // The server may have saved the file before the connection went.
            case DriverError.connectionLost, DriverError.notConnected: nil
            // A statement saved the ones before it, and those after it were
            // to be saved by the COMMIT that failed.
            case _ where isWrapped && !endedInTransaction && report.succeeded > 0: nil
            default: endedInTransaction ? 0 : report.succeeded
            }
        }
        // A new connection never had them.
        let isLost = report.lostConnection || report.transactionError?.endsWithConnection == true
        if !isLost { await settings.putBack(on: session, authorization: authorization) }
        return report
    }

    /// Whether the script at `url` controls transactions itself near its
    /// start, as the output of `.dump` in the sqlite3 shell does. Such a
    /// script cannot run inside another transaction.
    public static func opensTransaction(_ url: URL, on session: Session) -> Bool {
        let headLength = 65536
        guard let file = try? ScriptFile(url), let head = try? file.peek(headLength) else { return false }
        let header = try? BackupFileHeader.read(from: file)
        var splitter = SQLScriptSplitter(
            syntax: .init(driver: session.config.driver), skipsClientInput: true, isFormat1Backup: header == .format1
        )
        var statements: [SQLStreamStatement] = []
        do {
            try splitter.feed(head, into: &statements)
            if head.count < headLength { try splitter.finish(into: &statements) }
        } catch {
            // The run reports what cannot be read, with its line.
        }
        return statements.contains { session.controlsTransaction($0.sql) }
    }
}

extension Session {
    /// Whether a transaction is open on the connection, as far as that can be
    /// told. Waits for the statement that runs on it.
    public func hasOpenTransaction() async -> Bool {
        var state = await serverTransactionState()
        if state == .unknown { state = await probedTransactionState() }
        return switch state {
        case .open: true
        case .none: false
        case .unknown: SessionStateTracker.shared.openTransactionOrigin(for: id) != nil
        }
    }
}

extension SQLScriptRunner.Report {
    fileprivate mutating func add(_ failure: SQLScriptRunner.Failure) {
        failed += 1
        if failures.count < TransactionScope.reportedFailures { failures.append(failure) }
        if failed > 1, refusedCommit == nil, case DriverError.commitRolledBack = failure.error { refusedCommit = failure }
    }
}
