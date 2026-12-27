import BerryDriverKit
import BerryTunnel
import Foundation

/// The physical connection behind a `Session`.
struct LiveConnection: Sendable {
    var connection: any DriverConnection
    /// The mode the driver was given for `connection`.
    var isReadOnly = false
    /// The database that a USE of the user's chose, nil when none did.
    var chosenDatabase: String?
    /// What the server is known as since a connection after the first one, nil
    /// where that is still what the configuration of the session says.
    var server: KnownServer?
    /// What went with connections that were lost and not yet replaced.
    var loss: SessionLoss?
    /// What nobody would know if the connection ended now.
    var unanswered = UnansweredStatements()
}

/// The statements without an answer whose outcome matters once the connection
/// is gone. Several can be on their way at a time: the driver sends one after
/// the other, so the answer to a long read says nothing about the COMMIT that
/// waited behind it.
struct UnansweredStatements: Sendable {
    private struct Statement {
        let number: Int
        /// It can have committed the user's transaction.
        var mayCommit: Bool
        /// It can have changed the current database.
        var maySwitch: Bool
        /// The last number given out when it ended without an answer.
        var end: Int?
    }

    private var statements: [Statement] = []
    private var count = 0

    var mayCommit: Bool { statements.contains { $0.mayCommit } }
    var maySwitch: Bool { statements.contains { $0.maySwitch } }

    /// Returns the number of the statement, for `end`.
    mutating func send(mayCommit: Bool, maySwitch: Bool) -> Int {
        count += 1
        if mayCommit || maySwitch {
            statements.append(Statement(number: count, mayCommit: mayCommit, maySwitch: maySwitch))
        }
        return count
    }

    /// The statement ended. With an answer nothing is open about it, nor
    /// about an earlier one that had been given up when this one was sent:
    /// the server takes them in order. `tellsDatabase` says that the current
    /// database is known.
    mutating func end(_ number: Int, isAnswered: Bool, tellsDatabase: Bool) {
        for index in statements.indices where statements[index].number == number { statements[index].end = count }
        guard isAnswered else { return }
        for index in statements.indices {
            let isPast = statements[index].end.map { $0 < number } ?? false
            guard isPast || statements[index].number == number else { continue }
            statements[index].mayCommit = false
            if tellsDatabase { statements[index].maySwitch = false }
        }
        statements.removeAll { !$0.mayCommit && !$0.maySwitch }
    }

    /// The connection is gone. The count goes on, so that what still runs has
    /// no number of a later statement.
    mutating func forget() { statements = [] }
}

/// What a session had on a connection that was lost.
public struct SessionLoss: Sendable, Equatable {
    /// A transaction of the user's was open.
    public var hadTransaction = false
    /// The changed settings that were not put back, by name.
    public var settings: [String] = []
    /// Something that has no name in `settings` was not put back, such as a
    /// temporary table.
    public var hadOtherState = false
    /// The transaction was being committed, and the server did not answer.
    public var commitUnanswered = false
    /// A statement that can change the current database got no answer.
    public var databaseInDoubt = false

    public init(
        hadTransaction: Bool = false, settings: [String] = [], hadOtherState: Bool = false,
        commitUnanswered: Bool = false, databaseInDoubt: Bool = false
    ) {
        self.hadTransaction = hadTransaction
        self.settings = settings
        self.hadOtherState = hadOtherState
        self.commitUnanswered = commitUnanswered
        self.databaseInDoubt = databaseInDoubt
    }

    public var isNothing: Bool { self == SessionLoss() }

    /// With what an earlier loss took that nobody has seen to yet.
    package func adding(_ earlier: SessionLoss) -> SessionLoss {
        SessionLoss(
            hadTransaction: hadTransaction || earlier.hadTransaction,
            settings: earlier.settings + settings.filter { !earlier.settings.contains($0) },
            hadOtherState: hadOtherState || earlier.hadOtherState,
            commitUnanswered: commitUnanswered || earlier.commitUnanswered,
            databaseInDoubt: databaseInDoubt || earlier.databaseInDoubt
        )
    }

    /// What the next statement could be wrong about.
    fileprivate var refusals: [DriverError.NotSentReason] {
        var reasons: [DriverError.NotSentReason] = []
        if commitUnanswered { reasons.append(.commitUnanswered) }
        if hadTransaction { reasons.append(.transactionLost) }
        if databaseInDoubt { reasons.append(.databaseInDoubt) }
        if hadOtherState { reasons.append(.temporaryStateLost) }
        let decisive = settings.filter(SessionSettingReader.decidesWrites)
        if !decisive.isEmpty { reasons.append(.settingsLost(decisive)) }
        return reasons
    }
}

extension Optional<SSHTunnel> {
    /// `SSHTunnel.close(after:)`; `error` itself without a tunnel.
    package func close(after error: any Error) async -> any Error {
        guard let tunnel = self else { return error }
        return await tunnel.close(after: error)
    }

    /// Throws when a statement sent now could not reach the server.
    package func requireConnected() throws {
        if self?.isConnected == false { throw DriverError.notSent(.connectionDown) }
    }

    /// `error` as the person has to read it. A statement cut off by the end
    /// of the SSH connection is never sent again, and nobody knows what
    /// became of a write.
    ///
    /// `wasLost` says that the connection the statement was given to is gone.
    /// The tunnel can be back up by the time the error arrives. A driver also
    /// says `notConnected` of a statement it had sent, so that is no proof
    /// that the server never got it.
    package func interruption(of error: DriverError, isWrite: Bool, wasLost: Bool = false) -> DriverError {
        guard let tunnel = self else { return error }
        switch error {
        case .cancelled, .notSent: return error
        // The server had answered the statement.
        case .queryFailed(_, let code, let fields) where code != nil || fields != nil: return error
        case let answered where answered.isAnsweredWithUnknownOutcome: return error
        // The driver can hear of the end before the tunnel does.
        case .connectionLost: break
        default: if tunnel.isConnected, !wasLost { return error }
        }
        return isWrite ? .writeOutcomeUnknown : .interrupted
    }
}

extension Session {
    /// False while the SSH connection is down, or the session waits for its
    /// new connection. A statement given now is refused, so nobody needs to
    /// be asked about it.
    package var canSend: Bool { tunnel?.isConnected != false && !gate.isSuspended }

    /// The connection that the current task's turn was taken on, for what is
    /// sent past `QueryService`. Throws once that one was lost: the session
    /// can have another by then, which has nothing of what the work set up.
    func connectionOfTurn() throws -> any DriverConnection {
        // Read first, since a turn is lost before its connection is replaced.
        let connection = connection
        guard !SessionGate.held.contains(where: \.isLost) else { throw DriverError.notSent(.connectionDown) }
        return connection
    }

    /// The SSH connection dropped and every statement with it. Until
    /// `ConnectionManager.reopen(_:)`, the session refuses whatever is asked
    /// of it, and the open transaction is taken as gone, since the server
    /// rolls it back.
    ///
    /// Returns what the session lost since it last had a connection.
    public func suspend() -> SessionLoss {
        gate.suspend(with: .notSent(.connectionDown))
        let (keepsDatabase, unanswered) = live.withLock { live in
            defer { live.unanswered.forget() }
            return (live.chosenDatabase != nil, live.unanswered)
        }
        var loss = SessionStateTracker.shared.loseConnection(sessionID: id, keepsDatabase: keepsDatabase)
        leaveTransactionUnknown()
        loss.commitUnanswered = unanswered.mayCommit
        loss.databaseInDoubt = unanswered.maySwitch
        if loss.commitUnanswered { loss.hadTransaction = false }
        let taken = loss
        return live.withLock { live in
            let all = live.loss.map(taken.adding) ?? taken
            live.loss = all
            return all
        }
    }

    /// Tells the history that the end of the lost transaction is not known.
    /// The session goes on, and its next COMMIT must not count for the
    /// statements of that one.
    private func leaveTransactionUnknown() {
        if recordHistory { QueryService.historySink?.transactionEndedUnknown(sessionID: id) }
    }

    /// Notes that `sql` is about to be sent, and what its outcome decides.
    /// Returns its number for `noteEnd`, nil without a tunnel.
    func noteSending(_ sql: String) -> Int? {
        guard tunnel != nil else { return nil }
        let tracker = SessionStateTracker.shared
        let holdsTransaction = tracker.state(for: id).isAutocommitOff
            || [.statement, .manual].contains(tracker.openTransactionOrigin(for: id))
        let commit = holdsTransaction && mayCommit(sql)
        // MySQL's USE INDEX names no database.
        let database = connection is any CurrentDatabaseAnnouncing
            && sql.range(of: #"\bUSE\b(?!\s+(INDEX|KEY)\b)"#, options: [.regularExpression, .caseInsensitive]) != nil
        return live.withLock { $0.unanswered.send(mayCommit: commit, maySwitch: database) }
    }

    /// The statement with that number ended, `isAnswered` also with an error.
    /// An answer keeps the database the connection is in when it is not the
    /// one of the configuration, to go back to it on a new connection: a
    /// batch that fails stays in the database it chose. PostgreSQL has no
    /// USE, and its connection announces none.
    func noteEnd(of number: Int, isAnswered: Bool) {
        let database = isAnswered ? (connection as? any CurrentDatabaseAnnouncing)?.announcedDatabase : nil
        live.withLock { live in
            live.unanswered.end(number, isAnswered: isAnswered, tellsDatabase: database != nil)
            guard let database else { return }
            if live.chosenDatabase != nil || database != config.database { live.chosenDatabase = database }
        }
    }

    /// Whether the server can have committed the open transaction at `sql`.
    /// True for too many statements rather than too few: "not saved" must
    /// never be wrong.
    private func mayCommit(_ sql: String) -> Bool {
        let namesCommit = sql.range(
            of: #"\b(COMMIT|AUTOCOMMIT)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
        if namesCommit { return true }
        if sql.drop(while: \.isWhitespace).prefix(8).uppercased() == "ROLLBACK" { return false }
        if config.driver == .sqlserver { return TransactSQLSessionReader(sql).mayChangeTransaction }
        let transactions = dialect.transactions
        return transactions.mayRollBackInsteadOfCommitting(sql) || transactions.mayCommitImplicitly(sql)
    }

    /// Goes on with what was decided about the server while this session was
    /// open. The next connection is held to it.
    package func recognise(_ server: KnownServer) { live.withLock { $0.server = server } }

    /// Puts back what the app can on `connection`. A database that cannot be
    /// chosen again fails the reopening: statements would run in another one.
    fileprivate func restoreState(on connection: any DriverConnection) async throws {
        if let database = live.withLock({ $0.chosenDatabase }) { try await connection.setDatabase(database) }
        if let names = SessionStateTracker.shared.names(sessionID: id) {
            for try await _ in connection.execute(names) {}
        }
    }

    /// Goes on with `connection` and returns the one it replaces.
    fileprivate func resume(with connection: any DriverConnection, isReadOnly: Bool) -> any DriverConnection {
        let (old, loss) = live.withLock { live in
            defer {
                live.connection = connection
                live.isReadOnly = isReadOnly
                live.loss = nil
            }
            return (live.connection, live.loss ?? SessionLoss())
        }
        // Once more, for what entered the history after the loss: a statement
        // that had ended just before it, or the held rounds of a repeated one.
        leaveTransactionUnknown()
        gate.resume(refusingNext: loss.refusals)
        // What a grid shows of the transaction is read again, which needs the
        // new connection.
        if loss.hadTransaction || loss.commitUnanswered { SessionStateTracker.shared.announceUndone(sessionID: id) }
        return old
    }
}

extension ConnectionManager {
    /// Gives a suspended session a new connection through its tunnel, which
    /// is back up. The session keeps its identity and its `config`. Nothing
    /// that ran before is sent again.
    ///
    /// The connection is read-only when the session is now, also when the
    /// mode was turned on after it had connected. The driver sets the mode
    /// while it connects, and until `resume(with:isReadOnly:)` nobody but
    /// this method has the connection.
    public func reopen(_ session: Session) async throws {
        guard let driver = driverType(session.config.driver) else { throw DriverError.notConnected }
        var config = session.effectiveConfig
        var connection = try await connectAgain(session, with: config, driver: driver)
        // Turned on while this connected. It is never turned off for a
        // session, so once more is enough.
        if !config.isReadOnly, session.effectiveConfig.isReadOnly {
            await connection.close()
            config = session.effectiveConfig
            connection = try await connectAgain(session, with: config, driver: driver)
        }
        let old = session.resume(with: connection, isReadOnly: config.isReadOnly)
        // A driver can wait for a goodbye that never arrives.
        Task { await old.close() }
    }

    /// Another connection for `session`, with the state of the lost one that
    /// the app can put back.
    private func connectAgain(
        _ session: Session, with config: ConnectionConfig, driver: any DatabaseDriver.Type
    ) async throws -> any DriverConnection {
        guard sessions[session.id] != nil else { throw DriverError.notConnected }
        let role = OwnSessionRole.main
        let (connection, met) = try await config.meetingServer(isAttended: false) { [ownSessions] server in
            try await OwnConnection.open(
                server, named: role.applicationName, role: role, sessionID: session.id,
                profileID: session.profileID, driver: driver, ownSessions: ownSessions
            )
        }
        do {
            try await session.restoreState(on: connection)
            guard sessions[session.id] != nil else { throw DriverError.notConnected }
            try Task.checkCancellation()
        } catch {
            await connection.close()
            throw error
        }
        if let server = met.recognition?.known { session.recognise(server) }
        return connection
    }
}
