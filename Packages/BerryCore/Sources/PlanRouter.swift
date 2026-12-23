import BerryDriverKit
import Foundation

/// Makes the query plans of a workspace's sessions on connections of their
/// own, so that a plan neither waits for the user's statements, nor runs in
/// the user's transaction, nor is ended by a cancel meant for them.
///
/// `capture` is the entry for a plan that a session asks for. Where the plan
/// is made depends on what the session's own connection holds, which is read
/// from `SessionStateTracker` and from the connection's last announcements.
/// Nothing is sent to that connection to find out.
public struct PlanRouter: Sendable {
    /// Where a plan is made.
    enum Place: Sendable, Equatable {
        case ownConnection
        /// The session's connection of `ReadOnlyConnections`.
        case readOnly
        /// The session's connection of `PlanConnections`, in `database` when
        /// one is given.
        case plain(database: String?)
    }

    /// Plans that the server makes on a read-only connection.
    let readOnly: ReadOnlyConnections
    /// The others.
    let plain: PlanConnections
    private let tracker: SessionStateTracker

    /// How long a plan on the read-only connection may take. The user can
    /// stop it earlier; the bound ends one that nobody waits for any longer.
    static let timeout: Duration = .seconds(60)

    public init() {
        self.init(readOnly: ReadOnlyConnections(purpose: .plan), plain: PlanConnections())
    }

    init(readOnly: ReadOnlyConnections, plain: PlanConnections, tracker: SessionStateTracker = .shared) {
        self.readOnly = readOnly
        self.plain = plain
        self.tracker = tracker
    }

    /// Opens ahead of the first plan what takes a login to open; see
    /// `PlanConnections.openEarly(for:)`.
    public func openEarly(for session: Session) async {
        await plain.openEarly(for: session)
    }

    /// Ends the plans of the session and closes its connections. The session
    /// gets none again.
    public func close(sessionID: UUID) async {
        async let readOnlyClosed: Void = readOnly.close(sessionID: sessionID)
        await plain.close(sessionID: sessionID)
        await readOnlyClosed
    }

    /// Closes every connection, and opens none afterwards.
    public func closeAll() async {
        async let readOnlyClosed: Void = readOnly.closeAll()
        await plain.closeAll()
        await readOnlyClosed
    }

    /// `QueryService.capturePlan`, on a connection of its own where that
    /// gives the plan the session's own connection would give.
    ///
    /// The session's own connection makes the plan, as `capturePlan` states,
    /// when it holds something the plan depends on and another connection
    /// cannot see, when the request may do more than plan, and when no other
    /// connection can be opened or brought to the session's database. SQL
    /// Server refuses the plan of a session that holds a transaction, a
    /// temporary object or a setting that changes its answers
    /// (`PlanRefusedOnSessionState`).
    public func capture(
        _ steps: PlanSteps, on session: Session, authorization: WriteAuthorization? = nil
    ) async throws -> RawPlan {
        let place = try self.place(for: steps, on: session)
        do {
            switch place {
            case .ownConnection:
                break
            case .readOnly:
                return try await captureReadOnly(steps, on: session, authorization: authorization)
            case .plain(let database):
                return try await plain.withLease(for: session) { connection in
                    try await QueryService.capturePlan(
                        steps, of: session, onSide: connection, database: database, authorization: authorization
                    )
                }
            }
        } catch let error where Self.neverAsked(error) {
            // The session's own connection is asked below.
        }
        return try await QueryService.capturePlan(steps, on: session, authorization: authorization)
    }

    private func captureReadOnly(
        _ steps: PlanSteps, on session: Session, authorization: WriteAuthorization?
    ) async throws -> RawPlan {
        let lease = try await readOnly.lease(for: session)
        do {
            try Task.checkCancellation()
            let plan = try await QueryService.capturePlan(
                steps, on: session,
                via: { lease.connection.executeReadOnly($0, timeout: Self.timeout) }, authorization: authorization
            )
            await lease.finish(failed: false)
            return plan
        } catch {
            await lease.finish(failed: !error.isCancellation)
            throw error
        }
    }

    /// Whether the plan request was not sent because there was no other
    /// connection to send it on.
    private static func neverAsked(_ error: any Error) -> Bool {
        error is ReadOnlyConnectionUnavailable || error is PlanConnectionUnavailable
    }

    // MARK: - Where a plan is made

    func place(for steps: PlanSteps, on session: Session) throws -> Place {
        if steps.switchesSession { return try placeOfSwitching(session) }
        let state = tracker.state(for: session.id)
        if state.isHiddenFromOtherConnections || tracker.hasChangedSettings(sessionID: session.id) {
            return .ownConnection
        }
        let driver = session.config.driver
        // An ANALYZE typed in front of the statement. The write gate reads
        // that as the statement alone, so it lets a SELECT through.
        if Self.mayRunStatement(steps.plan, driver: driver) { return .ownConnection }
        // A request that plans nothing or that the write gate asks about.
        guard DangerGuard.classify(steps.plan, driver: driver).allSatisfy({ $0.effect == .read }) else {
            return .ownConnection
        }
        if let database = session.requiredDatabase, database != session.config.database { return .ownConnection }
        if driver == .sqlite, Self.isPrivateDatabase(session.config.filePath) { return .ownConnection }
        guard ReadOnlyConnections.supports(session) else { return .plain(database: nil) }
        guard driver == .mysql else { return .readOnly }
        // The read-only connection refuses a text with an executable comment
        // (`ReadOnlyAllowlist`), and what is in it depends on the server.
        if ExecutableComment.mayOccur(in: steps.plan) { return .ownConnection }
        return Self.plansWrite(steps.plan) ? .plain(database: nil) : .readOnly
    }

    /// For a request that makes the session answer with plans.
    private func placeOfSwitching(_ session: Session) throws -> Place {
        // An import or edits of the app's own, whose transaction the user
        // cannot end. The session's connection makes the plan after it, and
        // what the session holds is looked at then.
        if tracker.openTransactionOrigin(for: session.id) == .scope { return .ownConnection }
        try QueryService.refuseStateHeld(in: tracker, sessionID: session.id)
        // A setting such as FORCEPLAN or a login changed with EXECUTE AS can
        // change the plan, and is not on another connection.
        if tracker.hasChangedSettings(sessionID: session.id) { return .ownConnection }
        guard let database = (session.connection as? any CurrentDatabaseAnnouncing)?.announcedDatabase else {
            return .ownConnection
        }
        if let required = session.requiredDatabase, required != database { return .ownConnection }
        return .plain(database: database)
    }

    /// A SQLite database that only the connection that made it can see: one
    /// in memory, or a temporary one, which an empty name stands for
    /// (https://www.sqlite.org/inmemorydb.html).
    static func isPrivateDatabase(_ path: String?) -> Bool {
        guard let path, !path.isEmpty else { return true }
        if path == ":memory:" { return true }
        return path.hasPrefix("file::memory:") || path.contains("mode=memory")
    }

    /// Whether the options after the EXPLAIN that `plan` begins with can make
    /// the server run the statement behind them.
    static func mayRunStatement(_ plan: String, driver: DriverID) -> Bool {
        guard let tokens = SQLLexer.lex(plan, driver: driver).statements.first?.tokens else { return true }
        return SQLExplainPrefix(
            tokens.map { SQLStatementClassifier.Token($0, in: plan) }, after: 0, in: plan
        ).mayRun
    }

    /// Whether MySQL or MariaDB is asked for the plan of a write, which they
    /// refuse in a read-only transaction. MariaDB refuses `SELECT … FOR
    /// UPDATE` there as well (observed on 11.8), also in a subquery. `plan`
    /// runs nothing. Taking a read for a write only sends it to the other
    /// connection.
    static func plansWrite(_ plan: String) -> Bool {
        guard let tokens = SQLLexer.lex(plan, driver: .mysql).statements.first?.tokens else { return false }
        return tokens.contains { token in
            guard token.kind == .word else { return false }
            switch token.text(in: plan).uppercased() {
            case "UPDATE": return true
            // INSERT() and REPLACE() are also functions of a read.
            case "INSERT", "REPLACE", "DELETE": return token.depth == 0
            default: return false
            }
        }
    }
}

/// The plan connection could not be opened, or not brought to the session's
/// database. The plan was not asked for.
struct PlanConnectionUnavailable: Error {
    let reason: any Error
}
