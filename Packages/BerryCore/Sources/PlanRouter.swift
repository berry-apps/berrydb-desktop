import BerryDriverKit
import Foundation

/// Makes the query plans of a workspace's sessions on connections of their
/// own, so that a plan neither waits for the user's statements, nor runs in
/// the user's transaction, nor is ended by a cancel meant for them.
///
/// `capture` is the entry for a plan that the user asks for. The others make
/// a plan on a connection of its own or not at all: `captureInBackground` for
/// a plan nobody asked for, `captureAside` for the plan stored with a run
/// that has ended, and `captureForAssistant`. Where a plan is made depends on
/// what the session's own connection holds, which is read from
/// `SessionStateTracker` and from the connection's last announcements.
/// Nothing is sent to that connection to find out.
public struct PlanRouter: Sendable {
    /// Where a plan is made.
    enum Place: Sendable, Equatable {
        case ownConnection
        case side(SidePlace)
    }

    /// Which connection other than the session's own makes a plan.
    enum SidePlace: Sendable, Equatable {
        /// The session's connection of `ReadOnlyConnections`.
        case readOnly
        /// The session's connection of `PlanConnections`, in `database` when
        /// one is given.
        case plain(database: String?)
    }

    private typealias Surroundings = ReadOnlyConnections.Surroundings

    /// Plans that the server makes on a read-only connection.
    let readOnly: ReadOnlyConnections
    /// The others.
    let plain: PlanConnections
    /// How long one statement for a review of a schema change may take.
    var reviewTimeout: Duration = PlanRouter.reviewTimeout
    private let tracker: SessionStateTracker

    /// How long a plan on the read-only connection may take. The user can
    /// stop it earlier; the bound ends one that nobody waits for any longer.
    ///
    /// PostgreSQL and MariaDB end a plan at the bound, and MySQL the plan of
    /// a SELECT. SQLite has no time limit.
    static let timeout: Duration = .seconds(60)
    /// The same for a plan nobody asked for. It is made on the connection
    /// that Explain in the editor uses, which can wait behind it, and nobody
    /// can stop it.
    static let backgroundTimeout: Duration = .seconds(10)
    /// The same for each request of `captureAside`, whose caller waits for it
    /// with a save.
    static let asideTimeout: Duration = .seconds(15)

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

    /// `ReadOnlyConnections.abandon(sessionID:)`. `PlanConnections` asks a
    /// connection whether it still answers before each lease.
    public func abandon(sessionID: UUID) async { await readOnly.abandon(sessionID: sessionID) }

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
        if case .side(let place) = try place(for: steps, on: session) {
            do {
                return try await capture(
                    steps, on: session, at: place, timeout: Self.timeout, authorization: authorization
                )
            } catch let error where Self.neverAsked(error) {
                // The session's own connection is asked below.
            }
        }
        return try await QueryService.capturePlan(steps, on: session, authorization: authorization)
    }

    /// The plan the assistant asks for. The session's own connection never
    /// makes it, except on SQL Server, where `capture` decides: that server
    /// runs nothing while a session answers with plans.
    ///
    /// An open transaction does not keep the plan from being made on the
    /// other connection, which does not see its uncommitted changes. On MySQL
    /// and MariaDB that connection goes to the database that a `USE` chose,
    /// when the session's connection knows it for certain, and runs the
    /// session's `SET NAMES utf8mb4`. Anything else that it reads differently
    /// refuses the plan, since a name can mean another table there. Throws
    /// `SidePlanRefused` then, and `PlanRefusedOnSessionState` as `capture`
    /// does.
    public func captureForAssistant(
        _ steps: PlanSteps, on session: Session, authorization: WriteAuthorization? = nil
    ) async throws -> RawPlan {
        guard !steps.switchesSession else {
            return try await capture(steps, on: session, authorization: authorization)
        }
        do {
            let (place, surroundings) = try assistantPlace(for: steps, on: session)
            return try await capture(
                steps, on: session, at: place, in: surroundings, timeout: Self.timeout, authorization: authorization
            )
        } catch {
            throw Self.asRefusal(error)
        }
    }

    /// Whether `captureForAssistant` would turn to the session's own
    /// connection. Sends nothing, and throws what that would throw before it
    /// sends anything.
    public func assistantUsesOwnConnection(for steps: PlanSteps, on session: Session) throws -> Bool {
        guard !steps.switchesSession else { return try place(for: steps, on: session) == .ownConnection }
        _ = try assistantPlace(for: steps, on: session)
        return false
    }

    private func assistantPlace(for steps: PlanSteps, on session: Session) throws -> (SidePlace, Surroundings) {
        let surroundings = try surroundings(of: session)
        let place = try sidePlace(
            for: steps, on: session, mindingSettings: true, mindingTransaction: false, following: surroundings
        )
        return (place, surroundings ?? Surroundings())
    }

    /// What another connection has to take over to read a statement as the
    /// session does, on MySQL and MariaDB. Nil on the other engines. Throws
    /// when the session holds more than that.
    private func surroundings(of session: Session) throws -> Surroundings? {
        guard session.config.driver == .mysql else { return nil }
        guard !tracker.holdsMoreThanItsDatabase(sessionID: session.id),
              !tracker.hasChangedOtherSettings(sessionID: session.id)
        else { throw SidePlanRefused.sessionState }
        var surroundings = Surroundings(names: tracker.names(sessionID: session.id))
        if tracker.state(for: session.id).hasSessionLocalState {
            guard let database = (session.connection as? any CurrentDatabaseAnnouncing)?.announcedDatabase else {
                throw SidePlanRefused.sessionState
            }
            surroundings.database = database
        }
        return surroundings
    }

    /// The plan of a statement that nobody asked for, made on a connection
    /// of its own or not at all: the session's connection is sent nothing,
    /// and nobody is asked to approve anything.
    ///
    /// A changed setting of the session, such as `enable_seqscan`, does not
    /// keep the plan from being made. The statement comes from the history
    /// and ran under the settings of its own time, which are not known.
    ///
    /// Throws `SidePlanRefused` where another connection is not to be had or
    /// not to be asked, and `CancellationError` when the caller was cancelled
    /// or the session was closed here. Any other error is about this one
    /// statement; `DriverError.cancelled` is among them, since a driver
    /// reports a plan that took too long with it.
    public func captureInBackground(_ steps: PlanSteps, on session: Session) async throws -> RawPlan {
        do {
            let place = try sidePlace(for: steps, on: session, mindingSettings: false)
            return try await capture(
                steps, on: session, at: place, timeout: Self.backgroundTimeout, isBackground: true
            )
        } catch {
            throw Self.asRefusal(error)
        }
    }

    /// The plan of a statement that already ran on the session, never made on
    /// the session's own connection, and whether it was measured. `rowLimit`
    /// is the automatic row limit the statement ran with, so that the plan is
    /// of the text that ran.
    ///
    /// Measuring runs the statement again. It is done only for a text proven
    /// to be a read, on the connection the server itself keeps read-only,
    /// since a function the text calls can still write; off production; and
    /// when `mayMeasure` says the run may be repeated. A failed measurement is
    /// followed by one request for the forecast. MySQL measures in this way
    /// only as text, which cannot be compared, so its plan is a forecast.
    ///
    /// MySQL and MariaDB plan a write only on a connection that can write,
    /// and MySQL can call a stored function while it plans
    /// (https://dev.mysql.com/doc/refman/8.4/en/derived-tables.html), so a
    /// write has no plan there.
    ///
    /// Throws as `captureInBackground` does, and nobody is asked to approve
    /// anything here either. A changed setting refuses the plan too, because
    /// the statement ran under it.
    package func captureAside(
        of statement: String, rowLimit: Int?, mayMeasure: Bool, on session: Session
    ) async throws -> (plan: RawPlan, kind: PlanKind) {
        let text = QueryService.applyAutoLimitIfNeeded(
            statement, dialect: session.dialect, driver: session.config.driver, limit: rowLimit
        )
        let estimate = try QueryService.planSteps(for: text, detail: .structured, on: session)
        do {
            let place = try sidePlace(for: estimate, on: session, mindingSettings: true)
            if session.config.driver == .mysql, place != .readOnly { throw SidePlanRefused.statement }
            if mayMeasure, place == .readOnly, let measured = Self.measuredSteps(for: text, on: session),
               let plan = try await measure(measured, on: session) {
                return (plan, .actual)
            }
            let plan = try await capture(
                estimate, on: session, at: place, timeout: Self.asideTimeout, isBackground: true
            )
            return (plan, .estimated)
        } catch {
            throw Self.asRefusal(error)
        }
    }

    /// The plan of a statement that another client's session runs in
    /// `database`, made on the read-only connection to that database or not
    /// at all. What the user's own session holds does not matter here: the
    /// statement is not one of its own.
    ///
    /// Throws as `captureInBackground` does, and nobody is asked to approve
    /// anything here either.
    func capture(_ steps: PlanSteps, inDatabase database: String, on session: Session) async throws -> RawPlan {
        guard !steps.switchesSession, !Self.mayRunStatement(steps.plan, driver: session.config.driver) else {
            throw SidePlanRefused.statement
        }
        // As in `sidePlace`: there is no other connection to turn to here.
        if session.config.driver == .mysql, ExecutableComment.mayOccur(in: steps.plan) || Self.plansWrite(steps.plan) {
            throw SidePlanRefused.statement
        }
        do {
            return try await captureReadOnly(
                steps, on: session, in: Surroundings(database: database), timeout: Self.asideTimeout,
                authorization: nil, isBackground: true
            )
        } catch {
            throw Self.asRefusal(error)
        }
    }

    /// The first cell of what `sql` answers on the connection that
    /// `capture(_:inDatabase:on:)` plans on, for what a plan depends on there.
    func text(from sql: String, inDatabase database: String, on session: Session) async -> String? {
        try? await onReadOnlyConnection(of: session, in: Surroundings(database: database)) { connection in
            var text: String?
            for try await event in connection.executeReadOnly(sql, timeout: Self.asideTimeout) {
                if case .rows(let rows) = event, text == nil { text = rows.first?.first?.displayString }
            }
            return text
        }
    }

    /// The request that has the server run `text` and measure it. Nil where
    /// the statement must not run a second time.
    private static func measuredSteps(for text: String, on session: Session) -> PlanSteps? {
        guard !session.isProduction, session.dialect.planSupport.actualForReads else { return nil }
        let driver = session.config.driver
        guard SQLReadProof.isPortablyReadOnly(text, driver: driver) else { return nil }
        guard let steps = try? QueryService.planSteps(for: text, kind: .actual, detail: .structured, on: session),
              steps.format == PlanReader.format(of: driver)
        else { return nil }
        guard DangerGuard.classify(steps.plan, driver: driver).allSatisfy({ $0.effect == .read }) else { return nil }
        return steps
    }

    /// The measured plan, or nil when the server gave none and may still give
    /// a forecast. `DriverError.cancelled` alone does not end the capture:
    /// drivers report a statement that took too long with it.
    private func measure(_ steps: PlanSteps, on session: Session) async throws -> RawPlan? {
        do {
            return try await capture(
                steps, on: session, at: .readOnly, timeout: Self.asideTimeout, isBackground: true
            )
        } catch let error where error is CancellationError || Self.neverAsked(error) {
            throw error
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    /// Makes the plan at `place` and nowhere else. `timeout` goes to the
    /// read-only connection only, where not every engine enforces it (see
    /// `Self.timeout`). An error for which `neverAsked` is true means that no
    /// connection was there to send the request on.
    private func capture(
        _ steps: PlanSteps, on session: Session, at place: SidePlace, in surroundings: Surroundings = Surroundings(),
        timeout: Duration, authorization: WriteAuthorization? = nil, isBackground: Bool = false
    ) async throws -> RawPlan {
        switch place {
        case .readOnly:
            return try await captureReadOnly(
                steps, on: session, in: surroundings, timeout: timeout, authorization: authorization,
                isBackground: isBackground
            )
        case .plain(let database):
            return try await plain.withLease(for: session) { connection in
                try await Self.bring(connection, to: surroundings)
                return try await QueryService.capturePlan(
                    steps, of: session, onSide: connection, database: database, authorization: authorization,
                    isBackground: isBackground
                )
            }
        }
    }

    /// Prepares a connection of `PlanConnections`, which one plan has to
    /// itself. It stays in the last session database it was brought to: once
    /// a session has changed its database, each of its plans names one.
    private static func bring(_ connection: any DriverConnection, to surroundings: Surroundings) async throws {
        do {
            if let database = surroundings.database,
               (connection as? any CurrentDatabaseAnnouncing)?.announcedDatabase != database {
                try await connection.setDatabase(database)
            }
            if let names = surroundings.names { for try await _ in connection.execute(names) {} }
            try Task.checkCancellation()
        } catch {
            throw error.isCancellation ? error : PlanConnectionUnavailable(reason: error)
        }
    }

    private func captureReadOnly(
        _ steps: PlanSteps, on session: Session, in surroundings: Surroundings, timeout: Duration,
        authorization: WriteAuthorization?, isBackground: Bool
    ) async throws -> RawPlan {
        try await onReadOnlyConnection(of: session, in: surroundings) { connection in
            try await QueryService.capturePlan(
                steps, on: session,
                via: {
                    StatementParameters.stream($0, binding: steps.binding, driver: session.config.driver) {
                        connection.executeReadOnly($0, parameters: $1.map(\.value), timeout: timeout)
                    }
                },
                authorization: authorization, isBackground: isBackground
            )
        }
    }

    private func onReadOnlyConnection<Answer: Sendable>(
        of session: Session, in surroundings: Surroundings, _ work: (any ReadOnlyExecuting) async throws -> Answer
    ) async throws -> Answer {
        var surroundings = surroundings
        if surroundings.database == session.config.database { surroundings.database = nil }
        let lease = try await readOnly.lease(for: session, in: surroundings)
        do {
            try Task.checkCancellation()
            let answer = try await work(lease.connection)
            await lease.finish(failed: false)
            return answer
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

    /// `error` as the `SidePlanRefused` it means to a caller that has no
    /// other connection to turn to, and any other error as it is.
    private static func asRefusal(_ error: any Error) -> any Error {
        if error is PlanRefusedOnSessionState { return SidePlanRefused.sessionState }
        return neverAsked(error) ? SidePlanRefused.noConnection : error
    }

    // MARK: - Where a plan is made

    /// Where `capture` has the plan made first.
    func place(for steps: PlanSteps, on session: Session) throws -> Place {
        do {
            return .side(try sidePlace(for: steps, on: session, mindingSettings: true))
        } catch is SidePlanRefused {
            return .ownConnection
        }
    }

    /// The connection other than the session's own that gives the plan the
    /// session's own would give. Throws `SidePlanRefused` when there is none,
    /// for a reason of the session before one of the statement, and
    /// `PlanRefusedOnSessionState` when SQL Server's session must not be
    /// asked for a plan either. `mindingSettings` refuses also a session
    /// whose changed settings can change the plan. Without
    /// `mindingTransaction`, an open transaction or autocommit off alone
    /// refuses nothing; SQL Server's session is not asked in one either way.
    /// With `following` the other connection takes that over from the
    /// session, which holds nothing more (`surroundings(of:)`).
    private func sidePlace(
        for steps: PlanSteps, on session: Session, mindingSettings: Bool, mindingTransaction: Bool = true,
        following surroundings: Surroundings? = nil
    ) throws -> SidePlace {
        if steps.switchesSession { return try sidePlaceOfSwitching(session, mindingSettings: mindingSettings) }
        if surroundings == nil {
            let state = tracker.state(for: session.id)
            if mindingTransaction ? state.isHiddenFromOtherConnections : state.hasSessionLocalState {
                throw SidePlanRefused.sessionState
            }
            if mindingSettings, tracker.hasChangedSettings(sessionID: session.id) { throw SidePlanRefused.sessionState }
        }
        let driver = session.config.driver
        if let database = session.requiredDatabase, database != surroundings?.database ?? session.config.database {
            throw SidePlanRefused.noConnection
        }
        if driver == .sqlite, Self.isPrivateDatabase(session.config.filePath) { throw SidePlanRefused.noConnection }
        // An ANALYZE typed in front of the statement. The write gate reads
        // that as the statement alone, so it lets a SELECT through.
        if Self.mayRunStatement(steps.plan, driver: driver) { throw SidePlanRefused.statement }
        // A request that plans nothing or that the write gate asks about.
        guard DangerGuard.classify(steps.plan, driver: driver).allSatisfy({ $0.effect == .read }) else {
            throw SidePlanRefused.statement
        }
        guard ReadOnlyConnections.supports(session) else { return .plain(database: nil) }
        guard driver == .mysql else { return .readOnly }
        // The read-only connection refuses a text with an executable comment
        // (`ReadOnlyAllowlist`), and what is in it depends on the server.
        if ExecutableComment.mayOccur(in: steps.plan) { throw SidePlanRefused.statement }
        // In read-only mode nothing goes to the other pool, whose connection
        // can be older than the mode.
        return Self.plansWrite(steps.plan) && !session.protection.isReadOnly ? .plain(database: nil) : .readOnly
    }

    /// For a request that makes the session answer with plans.
    private func sidePlaceOfSwitching(_ session: Session, mindingSettings: Bool) throws -> SidePlace {
        // An import or edits of the app's own, whose transaction the user
        // cannot end. In `capture` the session's connection makes the plan
        // after it, and what the session holds is looked at then.
        if tracker.openTransactionOrigin(for: session.id) == .scope { throw SidePlanRefused.sessionState }
        try QueryService.refuseStateHeld(in: tracker, sessionID: session.id)
        // A setting such as FORCEPLAN or a login changed with EXECUTE AS can
        // change the plan, and is not on another connection.
        if mindingSettings, tracker.hasChangedSettings(sessionID: session.id) { throw SidePlanRefused.sessionState }
        guard let database = (session.connection as? any CurrentDatabaseAnnouncing)?.announcedDatabase else {
            throw SidePlanRefused.noConnection
        }
        if let required = session.requiredDatabase, required != database { throw SidePlanRefused.noConnection }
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
    /// connection, or has a listed statement opened in a tab for its plan.
    static func plansWrite(_ plan: String) -> Bool {
        guard let tokens = SQLLexer.lex(plan, driver: .mysql).statements.first?.tokens else { return false }
        return tokens.indices.contains { index in
            let token = tokens[index]
            guard token.kind == .word else { return false }
            switch token.text(in: plan).uppercased() {
            case "UPDATE": return true
            case "DELETE": return token.depth == 0
            // INSERT() and REPLACE() are also functions of a read.
            case "INSERT", "REPLACE":
                let isCall = index + 1 < tokens.count && tokens[index + 1].kind == .punctuation("(")
                return token.depth == 0 && !isCall
            default: return false
            }
        }
    }
}

/// Why a plan was not made on a connection other than the session's own, for
/// a caller that has it made there or not at all. Nothing was sent.
public enum SidePlanRefused: Error, Sendable, Equatable {
    /// The session holds a transaction or state that another connection does
    /// not see.
    case sessionState
    /// This text may do more than plan, or only the session's connection can
    /// plan it.
    case statement
    /// No other connection to the session's database can be had.
    case noConnection
}

/// The plan connection could not be opened, or not brought to the session's
/// database. The plan was not asked for.
struct PlanConnectionUnavailable: Error {
    let reason: any Error
}

extension Session {
    /// Whether no other connection can see what this one works on: a SQLite
    /// database in memory, or a temporary one.
    public var hasPrivateDatabase: Bool {
        config.driver == .sqlite && PlanRouter.isPrivateDatabase(config.filePath)
    }

    /// The database that a connection of the app beside this one has to be
    /// brought to before it reads. Nil where it opens there already, and where
    /// the engine does not say which one is current.
    ///
    /// Throws `SidePlanRefused.noConnection` where another connection would
    /// read in another database.
    func databaseForSideConnection() throws -> String? {
        guard !hasPrivateDatabase else { throw SidePlanRefused.noConnection }
        if ReadOnlyConnections.supports(self) {
            // Their connections open in the database of the settings.
            guard (requiredDatabase ?? config.database) == config.database else { throw SidePlanRefused.noConnection }
            return nil
        }
        let database = requiredDatabase ?? (connection as? any CurrentDatabaseAnnouncing)?.announcedDatabase
        // `PlanConnections` leaves its connection in `master`.
        guard database != nil || config.driver != .sqlserver else { throw SidePlanRefused.noConnection }
        return database
    }
}

// MARK: - Reads of the app

extension PlanRouter {
    /// How long a search that the user waits for may take.
    public static let searchTimeout: Duration = .seconds(10)

    /// The rows of `statement`, which the app wrote itself, read on the
    /// connections of the plans: they see what is committed, and neither wait
    /// for the user's statements nor touch the user's transaction.
    ///
    /// Throws `SidePlanRefused.noConnection` where no other connection to the
    /// session's database is to be had, `SideReadTimedOut` after `timeout`,
    /// and `CancellationError` when the caller was cancelled, which also stops
    /// the statement on the server.
    func rows(of statement: ReadingStatement, on session: Session, timeout: Duration) async throws -> [[BerryValue]] {
        let place = try readPlace(on: session)
        do {
            return try await withThrowingTaskGroup(of: [[BerryValue]].self) { group in
                group.addTask { try await self.read(statement, on: session, at: place, timeout: timeout) }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw SideReadTimedOut()
                }
                defer { group.cancelAll() }
                return try await group.next() ?? []
            }
        } catch {
            // A statement that was stopped can end with an error of the server.
            try Task.checkCancellation()
            throw Self.asRefusal(error)
        }
    }

    private func readPlace(on session: Session) throws -> SidePlace {
        let database = try session.databaseForSideConnection()
        return ReadOnlyConnections.supports(session) ? .readOnly : .plain(database: database)
    }

    private func read(
        _ statement: ReadingStatement, on session: Session, at place: SidePlace, timeout: Duration
    ) async throws -> [[BerryValue]] {
        switch place {
        case .readOnly:
            return try await onReadOnlyConnection(of: session, in: Surroundings()) { connection in
                let statement = try await statement.form(for: connection)
                let events = connection.executeReadOnly(statement.sql, parameters: statement.parameters, timeout: timeout)
                return try await ReadingConnection.answer(of: events, mostBytes: .max) {}.rows
            }
        case .plain(let database):
            return try await plain.withLease(for: session) { connection in
                try await Self.bring(connection, to: Surroundings(database: database))
                guard let binding = connection as? any ParameterBinding else { throw StatementParameters.Refusal.engine }
                let events = binding.execute(statement.sql, binding: statement.binding, in: database)
                return try await ReadingConnection.answer(of: events, mostBytes: .max) {}.rows
            }
        }
    }
}

/// A read of `PlanRouter.rows` took longer than it may.
public struct SideReadTimedOut: Error, Sendable {
    public init() {}
}
