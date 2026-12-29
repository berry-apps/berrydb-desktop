import BerryDriverKit
import Foundation

/// What a session's own connection holds that a second connection to the
/// same database would not see: a temporary object, a session setting, a
/// prepared statement or cursor, or an open transaction. A statement that
/// runs on another connection while any of them is held can read different
/// rows, or none, from what the user's next statement would read.
///
/// Fed by `QueryService` with every statement that succeeded on a session's
/// own connection. It reads the statements' keywords, so it misses state
/// made in other ways, such as a function that creates a temporary table; the
/// read-only connection then reads without that state, which can make a
/// statement see different rows but never lets it write.
///
/// MySQL and MariaDB run the text of an executable comment (`/*! … */`) or
/// skip it, depending on their version. A text that is the same command
/// either way is recorded like any other; for one that is not, `QueryService`
/// asks the server what it did (`Question.whatRan`).
///
/// A text that failed is not read, although the statements before the one
/// that failed may have run. Where the connection reports the server's
/// transaction state (`TransactionStateReporting`: SQLite, libSQL and SQL
/// Server), `QueryService` records that after a failed run too, and it wins
/// over the keywords for the open transaction. PostgreSQL and MySQL have to be
/// asked with statements (`TransactionStateProbing`), so `QueryService` asks
/// them only after a statement that can have ended the user's transaction
/// without saying so. A transaction that a script opened before it failed is
/// missed there until a `TransactionScope` finds it open. A COMMIT that
/// PostgreSQL answered with a rollback ends the transaction without a
/// question (`recordRolledBackCommit(_:sessionID:)`).
public final class SessionStateTracker: @unchecked Sendable {
    public struct State: Sendable, Equatable {
        /// Lasts until the session closes.
        public var hasSessionLocalState: Bool
        public var hasOpenTransaction: Bool
        /// MySQL's `autocommit` is off, or SQL Server's
        /// `IMPLICIT_TRANSACTIONS` is on: a later statement opens the next
        /// transaction without a keyword saying so, so this holds until the
        /// option is set back, whatever COMMIT or ROLLBACK do in between.
        public var isAutocommitOff: Bool

        public init(
            hasSessionLocalState: Bool = false,
            hasOpenTransaction: Bool = false,
            isAutocommitOff: Bool = false
        ) {
            self.hasSessionLocalState = hasSessionLocalState
            self.hasOpenTransaction = hasOpenTransaction
            self.isAutocommitOff = isAutocommitOff
        }

        /// Whether another connection would read the database differently
        /// from the session's own.
        public var isHiddenFromOtherConnections: Bool { hasSessionLocalState || hasOpenTransaction || isAutocommitOff }
    }

    enum Effect: Equatable {
        case sessionLocal
        /// `USE` on SQL Server, MySQL and MariaDB. Session state like
        /// `sessionLocal`, but nothing is lost with it when the connection
        /// ends.
        case changesDatabase
        /// MySQL's `SET NAMES utf8mb4`, as a statement that has the same
        /// effect on another connection. A setting like `changesSettings`.
        case setsNames(String)
        /// Changes something of the session that a query plan can depend on
        /// and that `State` leaves out, such as `SET enable_seqscan = off`.
        /// The rows a statement reads stay the same.
        case changesSettings
        /// The name of a setting that is no longer what a new connection
        /// has, for telling the user what a lost connection took with it.
        case namesSetting(String)
        /// The setting is again what a new connection has.
        case forgetsSetting(String)
        /// Every setting is.
        case forgetsSettings
        /// A backup that BerryDB made has kept a setting in a variable, to
        /// put it back at its end.
        case keepsSetting(in: String)
        /// It gives the setting the value that the variable holds.
        case putsBackSetting(String, from: String)
        /// Something without a name of its own ends with the connection, such
        /// as a temporary table, a prepared statement or a lock.
        case holdsUnnamedState
        case beginsTransaction
        case endsTransaction
        case turnsAutocommitOff
        case turnsAutocommitOn
        /// SQL Server's way back to autocommit, which commits nothing.
        case turnsImplicitTransactionsOff
        /// SQL Server's `SAVE TRANSACTION <name>`.
        case setsSavepoint(String)
        /// SQL Server's `ROLLBACK TRANSACTION <name>`, where the name is a
        /// savepoint's or the transaction's own.
        case rollsBackTo(String)
        /// What ran in the transaction, or after a savepoint in it, is no
        /// longer there.
        case undoesChanges
    }

    /// What is left to ask about the open transaction once a text that
    /// succeeded is recorded.
    enum Question {
        /// The text said all there is to know.
        case nothing
        /// Whether the server ended or opened a transaction without the text
        /// saying so.
        case whetherItChanged
        /// Which statement the server read in the text. Each element holds
        /// the effects of one it can be, for `recordAnswer(_:to:sessionID:)`.
        case whatRan([[Effect]])
    }

    /// Who opened the transaction a connection holds.
    enum TransactionOrigin: Sendable, Equatable {
        /// A statement the user ran, or a session setting.
        case statement
        /// `TransactionController`, for the user to commit or roll back.
        case manual
        /// A `TransactionScope`, which ends it itself.
        case scope
    }

    /// What an observer of a session is told.
    enum Change: Sendable {
        /// Whether the session holds a transaction, who opened it, or whether
        /// a scope runs inside it.
        case transaction
        /// What was applied in the user's transaction is no longer there, or
        /// what was applied after a savepoint in it: a ROLLBACK typed in the
        /// editor or sent by the app asked for it, or the server undid it on
        /// its own. It can come more than once for one transaction, and for
        /// one that no statement's keywords had shown to be open.
        case undone
    }

    /// Keeps a handler registered with `observe(sessionID:_:)` for as long as
    /// it is held.
    final class Observation: Sendable {
        private let end: @Sendable () -> Void

        fileprivate init(end: @escaping @Sendable () -> Void) { self.end = end }

        deinit { end() }
    }

    public static let shared = SessionStateTracker()

    private let lock = NSLock()
    private var states: [UUID: State] = [:]
    /// Sessions with local state other than the database `USE` chose.
    private var holdingMoreThanDatabase: Set<UUID> = []
    /// Sessions with a changed setting other than `names`.
    private var withChangedSettings: Set<UUID> = []
    /// The names of the settings changed on each session, in order.
    private var settingNames: [UUID: [String]] = [:]
    /// `settingNames` as they were at `Effect.keepsSetting`, by variable.
    private var keptNames: [UUID: [String: [String]]] = [:]
    /// Sessions that hold something `settingNames` has no name for.
    private var withUnnamedState: Set<UUID> = []
    /// The last `SET NAMES utf8mb4` of each session that ran one.
    private var names: [UUID: String] = [:]
    /// The savepoints of each session's open transaction, in their own case:
    /// SQL Server compares these names case-sensitively whatever its collation
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/save-transaction-transact-sql).
    private var savepoints: [UUID: Set<String>] = [:]
    /// Absent for a transaction that a statement opened.
    private var origins: [UUID: TransactionOrigin] = [:]
    /// Sessions on which a scope runs inside the transaction of the user.
    private var joined: Set<UUID> = []
    /// How many savepoints `TransactionScope` has named on each session.
    private var savepointCounts: [UUID: Int] = [:]
    /// How often an error undid the user's transaction on each session.
    private var undoneCounts: [UUID: Int] = [:]
    private var rollbackCounts: [UUID: Int] = [:]
    private var observers: [UUID: [UUID: @Sendable (Change) -> Void]] = [:]

    public init() {}

    public func state(for sessionID: UUID) -> State {
        lock.lock()
        defer { lock.unlock() }
        return states[sessionID] ?? State()
    }

    /// Whether a session of SQL Server, MySQL or MariaDB holds a temporary
    /// table, a prepared statement or the like, which end with its
    /// connection. `State` counts a changed database as well, since another
    /// connection would not be in it.
    func holdsMoreThanItsDatabase(sessionID: UUID) -> Bool {
        lock.withLock { holdingMoreThanDatabase.contains(sessionID) }
    }

    /// Whether a statement of the session changed a setting that `State`
    /// leaves out, so that the server can plan a statement differently there
    /// than on another connection. Told from the first words of the
    /// statements, so a setting changed by a function, such as PostgreSQL's
    /// `set_config`, is missed. Stays true when the setting is set back.
    package func hasChangedSettings(sessionID: UUID) -> Bool {
        lock.withLock { withChangedSettings.contains(sessionID) || names[sessionID] != nil }
    }

    /// `hasChangedSettings` without the `SET NAMES` that `names` returns.
    func hasChangedOtherSettings(sessionID: UUID) -> Bool {
        lock.withLock { withChangedSettings.contains(sessionID) }
    }

    /// The session's last `SET NAMES utf8mb4`, for a connection that is to
    /// read a statement as the session does. Nil when it ran none.
    func names(sessionID: UUID) -> String? {
        lock.withLock { names[sessionID] }
    }

    /// Records a text that succeeded on the session's own connection, its
    /// statements applied in order. SQL Server's texts are read as T-SQL; the
    /// others, or a text with no `driver`, by the keywords the other engines
    /// share.
    ///
    /// SQL Server answers a question about its transaction with a round trip
    /// that also resets the session's `@@ROWCOUNT`
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/rowcount-transact-sql),
    /// so there one is left only when the text can have opened or ended a
    /// transaction. After `Question.whatRan` nothing is recorded yet.
    @discardableResult
    func recordSucceeded(_ sql: String, sessionID: UUID, driver: DriverID? = nil) -> Question {
        if driver == .sqlserver {
            let reader = TransactSQLSessionReader(sql)
            record(reader.effects, sessionID: sessionID)
            return reader.mayChangeTransaction ? .whetherItChanged : .nothing
        }
        guard driver == .mysql, let (readings, areProven) = Self.effectsOfReadings(of: sql) else {
            record(Self.effects(of: sql, driver: driver), sessionID: sessionID)
            return .whetherItChanged
        }
        let stateOnly: [Effect] = [.sessionLocal, .changesDatabase, .changesSettings, .holdsUnnamedState]
        let transaction = readings.map { $0.filter { !stateOnly.contains($0) } }
        guard areProven, transaction.allSatisfy({ $0 == transaction[0] }) else {
            // Not proven, the server can have read any statement in it, and
            // one that undoes changes is what must not be missed. It has to
            // hold the word ROLLBACK. Without that test a grid's own read
            // with an unproven filter would be announced too, and each
            // announcement makes the grid read again.
            let mayUndo = !areProven && sql.range(of: "ROLLBACK", options: .caseInsensitive) != nil
            return .whatRan(mayUndo ? readings + [[.undoesChanges]] : readings)
        }
        // State that only some servers have made counts: a read on the
        // session's own connection is right with it and without it.
        record(
            transaction[0] + stateOnly.filter { effect in readings.contains { $0.contains(effect) } },
            sessionID: sessionID
        )
        return transaction[0].isEmpty ? .whetherItChanged : .nothing
    }

    /// Records a text after which `Question.whatRan` was left, with what the
    /// server answered. `.unknown` leaves the open transaction as it was.
    ///
    /// What the answer does not tell is taken as the case that must not be
    /// missed: changes that may be undone are announced, which costs what
    /// shows them one more read.
    func recordAnswer(_ serverState: ServerTransactionState, to readings: [[Effect]], sessionID: UUID) {
        let isScopes = isScopeRunning(sessionID: sessionID)
        var mayHaveUndone = false
        update(sessionID) {
            let before = states[sessionID] ?? State()
            var state = before
            if readings.contains(where: { $0.contains(.sessionLocal) }) {
                state.hasSessionLocalState = true
                holdingMoreThanDatabase.insert(sessionID)
            }
            if readings.contains(where: { $0.contains(.changesDatabase) }) { state.hasSessionLocalState = true }
            // With autocommit off the server always reports a transaction
            // (checked on servers by `MySQLTransactionScopeTests`).
            if serverState == .none {
                state.isAutocommitOff = false
            } else if readings.contains(where: { $0.contains(.turnsAutocommitOff) }) {
                state.isAutocommitOff = true
            }
            if state != before { states[sessionID] = state }
            if readings.contains(where: { $0.contains(.changesSettings) }) { withChangedSettings.insert(sessionID) }
            if readings.contains(where: { $0.contains(.holdsUnnamedState) }) { withUnnamedState.insert(sessionID) }
            apply(serverState, sessionID: sessionID)
            // A transaction that is still open rules out a ROLLBACK of all of
            // it, except with autocommit off, where it can be the next one.
            let hasNotEnded = serverState == .open && !state.isAutocommitOff
            mayHaveUndone = readings.contains { effects in
                guard effects.contains(.undoesChanges) else { return false }
                return !hasNotEnded || !effects.contains(.endsTransaction)
            }
        }
        // Announced once the state is recorded, which decides whether edits
        // in a grid still wait for the end of the transaction.
        guard mayHaveUndone else { return }
        countRollback(sessionID: sessionID)
        if !isScopes { announceUndone(sessionID: sessionID, wasAskedFor: true) }
    }

    private func record(_ effects: [Effect], sessionID: UUID) {
        guard !effects.isEmpty else { return }
        let isScopes = isScopeRunning(sessionID: sessionID)
        update(sessionID) { apply(effects, sessionID: sessionID) }
        // Announced also with no transaction known to be open: with MySQL's
        // autocommit off the server opens one that no statement names.
        guard effects.contains(.undoesChanges) else { return }
        countRollback(sessionID: sessionID)
        if !isScopes { announceUndone(sessionID: sessionID, wasAskedFor: true) }
    }

    /// Called with the lock held.
    private func apply(_ effects: [Effect], sessionID: UUID) {
        var state = states[sessionID] ?? State()
        for effect in effects {
            switch effect {
            case .sessionLocal:
                state.hasSessionLocalState = true
                holdingMoreThanDatabase.insert(sessionID)
            case .changesDatabase: state.hasSessionLocalState = true
            case .changesSettings: withChangedSettings.insert(sessionID)
            case .namesSetting(let name):
                if settingNames[sessionID]?.contains(name) != true { settingNames[sessionID, default: []].append(name) }
            case .forgetsSetting(let name): settingNames[sessionID]?.removeAll { $0 == name }
            case .forgetsSettings: settingNames[sessionID] = nil
            case .keepsSetting(let variable):
                keptNames[sessionID, default: [:]][variable] = settingNames[sessionID] ?? []
            case .putsBackSetting(let name, let variable):
                // The user had changed it before the backup did.
                if let kept = keptNames[sessionID]?[variable], kept.contains(name) { continue }
                settingNames[sessionID]?.removeAll { $0 == name }
            case .holdsUnnamedState: withUnnamedState.insert(sessionID)
            case .setsNames(let statement):
                names[sessionID] = statement
                settingNames[sessionID]?.removeAll { $0 == SessionSettingReader.characterSet }
            case .beginsTransaction: state.hasOpenTransaction = true
            case .endsTransaction:
                state.hasOpenTransaction = false
                savepoints[sessionID] = nil
            case .turnsAutocommitOff:
                state.isAutocommitOff = true
                state.hasOpenTransaction = true
            case .turnsAutocommitOn:
                // Commits only when autocommit was off; inside a transaction
                // opened with autocommit on it ends nothing.
                if state.isAutocommitOff { state.hasOpenTransaction = false }
                state.isAutocommitOff = false
            case .turnsImplicitTransactionsOff:
                // A statement may have opened a transaction while the option
                // was on, and it stays open until a COMMIT or ROLLBACK
                // (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-implicit-transactions-transact-sql).
                if state.isAutocommitOff { state.hasOpenTransaction = true }
                state.isAutocommitOff = false
            case .setsSavepoint(let name):
                savepoints[sessionID, default: []].insert(name)
            case .rollsBackTo(let name):
                if savepoints[sessionID]?.contains(name) == true { continue }
                state.hasOpenTransaction = false
                savepoints[sessionID] = nil
            case .undoesChanges: break
            }
        }
        states[sessionID] = state
    }

    /// Records what the server reported after a run on the session's own
    /// connection, which wins over what the statements' keywords said: an
    /// error can roll a transaction back, or a failed script can leave one
    /// open, without a keyword saying so. `.none` clears only the open
    /// transaction; autocommit stays off if it was, since the server opens
    /// the next transaction as soon as one ends. `.unknown` changes nothing.
    ///
    /// `afterFailure` says that the statement before it failed. A transaction
    /// of the user's that is gone then is announced as undone. A T-SQL batch
    /// that commits before it fails is announced too, and what shows the
    /// changes then only reads them once more.
    public func recordServerTransactionState(
        _ serverState: ServerTransactionState, sessionID: UUID, afterFailure: Bool = false
    ) {
        guard serverState != .unknown else { return }
        let origin = openTransactionOrigin(for: sessionID)
        update(sessionID) { apply(serverState, sessionID: sessionID) }
        if afterFailure, serverState == .none, let origin {
            countRollback(sessionID: sessionID)
            if origin != .scope { announceUndone(sessionID: sessionID) }
        }
    }

    /// Records that the server answered `sql`, which asked to commit, with a
    /// rollback (`DriverError.commitRolledBack`). The transaction is over,
    /// and AND CHAIN has opened the next one all the same (checked on a
    /// server by `PostgresTransactionScopeTests`).
    func recordRolledBackCommit(_ sql: String, sessionID: UUID) {
        let isScopes = openTransactionOrigin(for: sessionID) == .scope
        let opensNext = Self.opensNextTransaction(Self.words(in: sql, limit: 6))
        update(sessionID) { apply(opensNext ? .open : .none, sessionID: sessionID) }
        countRollback(sessionID: sessionID)
        if !isScopes { announceUndone(sessionID: sessionID) }
    }

    /// Called with the lock held.
    private func apply(_ serverState: ServerTransactionState, sessionID: UUID) {
        // A session with nothing recorded already reads as no transaction.
        if serverState == .none, states[sessionID] == nil { return }
        var state = states[sessionID] ?? State()
        switch serverState {
        case .none:
            state.hasOpenTransaction = false
            savepoints[sessionID] = nil
        case .open:
            state.hasOpenTransaction = true
        case .unknown:
            return
        }
        states[sessionID] = state
    }

    public func forget(sessionID: UUID) {
        update(sessionID) {
            states[sessionID] = nil
            holdingMoreThanDatabase.remove(sessionID)
            names[sessionID] = nil
            withChangedSettings.remove(sessionID)
            settingNames[sessionID] = nil
            keptNames[sessionID] = nil
            withUnnamedState.remove(sessionID)
            savepoints[sessionID] = nil
            origins[sessionID] = nil
            joined.remove(sessionID)
            savepointCounts[sessionID] = nil
            undoneCounts[sessionID] = nil
            rollbackCounts[sessionID] = nil
        }
    }

    /// Forgets what went with a lost connection, and returns it. The app
    /// puts back the last `SET NAMES`, and the database that a USE chose when
    /// `keepsDatabase`, so those stay recorded.
    func loseConnection(sessionID: UUID, keepsDatabase: Bool) -> SessionLoss {
        var loss = SessionLoss()
        update(sessionID) {
            let state = states[sessionID] ?? State()
            loss.hadTransaction = state.isAutocommitOff || [.statement, .manual].contains(currentOrigin(sessionID))
            loss.settings = settingNames[sessionID] ?? []
            loss.hadOtherState = withUnnamedState.contains(sessionID)
            states[sessionID] = State(hasSessionLocalState: keepsDatabase && state.hasSessionLocalState)
            holdingMoreThanDatabase.remove(sessionID)
            withChangedSettings.remove(sessionID)
            settingNames[sessionID] = nil
            keptNames[sessionID] = nil
            withUnnamedState.remove(sessionID)
            savepoints[sessionID] = nil
        }
        return loss
    }

    /// The settings that `sql` changes, as `SessionLoss.settings` names them.
    static func settings(changedBy sql: String, driver: DriverID) -> [String] {
        let all = driver == .sqlserver ? TransactSQLSessionReader(sql).effects : effects(of: sql, driver: driver)
        return all.compactMap { effect -> String? in
            guard case .namesSetting(let name) = effect else { return nil }
            return name
        }
    }

    // MARK: Who holds the transaction

    /// Who opened the transaction the session holds, nil when it holds none.
    func openTransactionOrigin(for sessionID: UUID) -> TransactionOrigin? {
        lock.lock()
        defer { lock.unlock() }
        return currentOrigin(sessionID)
    }

    /// Whether the session holds a transaction of the user's that no scope
    /// runs in now.
    func holdsUsersTransaction(sessionID: UUID) -> Bool {
        lock.withLock {
            guard currentOrigin(sessionID) != nil else { return false }
            return !isScopeRunningLocked(sessionID)
        }
    }

    /// Whether the statements sent now are a scope's. What such a scope
    /// undoes is its own work, which nothing shows as applied yet.
    func isScopeRunning(sessionID: UUID) -> Bool {
        lock.withLock { isScopeRunningLocked(sessionID) }
    }

    /// Called with the lock held.
    private func isScopeRunningLocked(_ sessionID: UUID) -> Bool {
        if joined.contains(sessionID) { return true }
        return currentOrigin(sessionID) == .scope
    }

    /// Names who opens the session's transaction: the one it holds, or the
    /// next one when it holds none, so that a scope's own transaction is
    /// never seen as the user's. It lasts until that transaction ends.
    func setTransactionOrigin(_ origin: TransactionOrigin, sessionID: UUID) {
        update(sessionID) { origins[sessionID] = origin }
    }

    /// Called once a scope has ended its transaction. One that is still open
    /// is the user's from then on: with IMPLICIT_TRANSACTIONS on, SQL Server
    /// opens two levels at a BEGIN TRANSACTION and COMMIT ends one
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-implicit-transactions-transact-sql).
    func endScopeOrigin(sessionID: UUID) {
        update(sessionID) {
            if origins[sessionID] == .scope { origins[sessionID] = nil }
        }
    }

    /// Whether a scope runs inside the user's transaction now. Ending that
    /// transaction meanwhile would take the scope's savepoint away.
    func isTransactionJoined(for sessionID: UUID) -> Bool {
        lock.withLock { joined.contains(sessionID) }
    }

    func setTransactionJoined(_ isJoined: Bool, sessionID: UUID) {
        update(sessionID) {
            if isJoined { joined.insert(sessionID) } else { joined.remove(sessionID) }
        }
    }

    /// Counts the savepoints named on a session, so that no two of one
    /// transaction share a name.
    func nextSavepointNumber(for sessionID: UUID) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let number = (savepointCounts[sessionID] ?? 0) + 1
        savepointCounts[sessionID] = number
        return number
    }

    /// Calls `handler` after each `Change` of the session, on the thread that
    /// recorded it.
    func observe(sessionID: UUID, _ handler: @escaping @Sendable (Change) -> Void) -> Observation {
        let id = UUID()
        lock.withLock { observers[sessionID, default: [:]][id] = handler }
        return Observation { [weak self] in self?.removeObserver(id, sessionID: sessionID) }
    }

    private func removeObserver(_ id: UUID, sessionID: UUID) {
        lock.withLock {
            observers[sessionID]?[id] = nil
            if observers[sessionID]?.isEmpty == true { observers[sessionID] = nil }
        }
    }

    /// Tells the observers that work in the user's transaction was undone.
    /// `wasAskedFor` says that a statement of the user's did it, which
    /// `undoneCount` leaves out.
    func announceUndone(sessionID: UUID, wasAskedFor: Bool = false) {
        let handlers = lock.withLock {
            if !wasAskedFor { undoneCounts[sessionID, default: 0] += 1 }
            return Array((observers[sessionID] ?? [:]).values)
        }
        // What a handler reads next is not part of the scope that ends here.
        SessionGate.$held.withValue([]) { for handler in handlers { handler(.undone) } }
    }

    /// How often an error undid the user's transaction, so that work which
    /// waited can tell whether the one it was meant for was lost. A ROLLBACK
    /// or ROLLBACK TO does not count: whoever sent it before that work knows
    /// what it undid, and ROLLBACK TO leaves the transaction open.
    func undoneCount(for sessionID: UUID) -> Int {
        lock.withLock { undoneCounts[sessionID] ?? 0 }
    }

    /// How often work in a transaction of the session was undone, whoever
    /// asked for it, or may have been.
    package func rollbackCount(for sessionID: UUID) -> Int {
        lock.withLock { rollbackCounts[sessionID] ?? 0 }
    }

    private func countRollback(sessionID: UUID) {
        lock.withLock { rollbackCounts[sessionID, default: 0] += 1 }
    }

    /// Called with the lock held.
    private func currentOrigin(_ sessionID: UUID) -> TransactionOrigin? {
        states[sessionID]?.hasOpenTransaction == true ? origins[sessionID] ?? .statement : nil
    }

    /// Runs `change` with the lock held, forgets who opened a transaction
    /// that it ended, and tells the observers once the lock is free.
    private func update(_ sessionID: UUID, _ change: () -> Void) {
        lock.lock()
        let before = currentOrigin(sessionID)
        let wasJoined = joined.contains(sessionID)
        change()
        if before != nil, currentOrigin(sessionID) == nil { origins[sessionID] = nil }
        let isSame = before == currentOrigin(sessionID) && wasJoined == joined.contains(sessionID)
        let handlers = isSame ? [] : Array((observers[sessionID] ?? [:]).values)
        lock.unlock()
        for handler in handlers { handler(.transaction) }
    }

    /// Whether anything was recorded for the session since it was last
    /// forgotten, so a test can tell a forgotten session from one recorded
    /// again with nothing held.
    func isTracking(sessionID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return states[sessionID] != nil
    }

    /// One pass over the text per statement it holds; a text without a
    /// semicolon is one statement and is not split. T-SQL is read by
    /// `TransactSQLSessionReader` instead.
    ///
    /// The server took the text, so one that cannot be cut is a routine
    /// without a `DELIMITER` line, and what its body holds has not run.
    static func effects(of sql: String, driver: DriverID? = nil) -> [Effect] {
        let split = sql.contains(";") ? try? StatementSplitter.split(sql, driver: driver).map(\.sql) : nil
        let statements = split ?? [sql]
        return statements.flatMap { effects(ofStatement: $0, driver: driver) }
    }

    private static func effects(ofStatement statement: String, driver: DriverID?) -> [Effect] {
        let lead = words(in: statement, limit: leadLength)
        switch lead.first {
        case "ROLLBACK", "ABORT":
            return [effect(of: statement, lead: lead, driver: driver), .undoesChanges].compactMap { $0 }
        case "PREPARE" where driver == .postgres && preparesTransaction(statement, lead: lead):
            // The session lets go of the transaction, and nobody sees
            // its rows until COMMIT PREPARED
            // (https://www.postgresql.org/docs/current/sql-prepare-transaction.html).
            return [.endsTransaction, .undoesChanges]
        default:
            let main = effect(of: statement, lead: lead, driver: driver)
            // The app puts it back itself.
            if case .setsNames? = main { return [main].compactMap { $0 } }
            var all = [main].compactMap { $0 }
            all += SessionSettingReader.effects(of: statement, lead: lead, driver: driver)
            if main == .sessionLocal || main == .changesSettings, lead.first != "SET", lead.first != "RESET" {
                all.append(.holdsUnnamedState)
            }
            return all
        }
    }

    /// How many words of a statement tell its effect.
    private static let leadLength = 6

    /// The effects of `sql` for each way a MySQL or MariaDB server can read
    /// it, `areProven` as in `SQLLexer.readings`, and false as well for a
    /// compound statement, whose body is not read. Nil for a text without an
    /// executable comment.
    private static func effectsOfReadings(of sql: String) -> (readings: [[Effect]], areProven: Bool)? {
        guard ExecutableComment.mayOccur(in: sql) else { return nil }
        let (readings, areProven) = SQLLexer.readings(sql, driver: .mysql)
        guard readings[0].hazards.contains(.executableComment) else { return nil }
        let leads: [[String]] = readings.map { reading in
            // The connection takes one statement at a time, so what follows
            // a `;` is the body of a trigger or a procedure.
            let tokens = (reading.statements.first?.tokens ?? []).lazy.filter { $0.kind == .word || $0.kind == .number }
            return tokens.prefix(leadLength).map { $0.text(in: sql).uppercased() }
        }
        // MariaDB's BEGIN NOT ATOMIC opens no transaction itself
        // (https://mariadb.com/kb/en/begin-end/).
        let isCompound = leads.contains { $0.starts(with: ["BEGIN", "NOT"]) }
        // Not every server runs what is in the comment, so a `SET NAMES`
        // there is a changed setting of which no more is known.
        let effects = leads.map { lead in
            Self.effects(ofStatement: lead.joined(separator: " "), driver: .mysql).flatMap { effect -> [Effect] in
                switch effect {
                case .setsNames: [.changesSettings, .holdsUnnamedState]
                // Only the first words are read here, so the name can be
                // wrong.
                case .namesSetting, .forgetsSetting, .forgetsSettings, .keepsSetting, .putsBackSetting:
                    [.holdsUnnamedState]
                default: [effect]
                }
            }
        }
        return (effects, areProven && !isCompound)
    }

    /// PREPARE TRANSACTION names the transaction with a string.
    /// `transaction` is also a valid name for a prepared statement, as in
    /// `PREPARE transaction AS SELECT 1`, and such a statement leaves the
    /// transaction open.
    private static func preparesTransaction(_ statement: String, lead: [String]) -> Bool {
        guard lead.dropFirst().first == "TRANSACTION" else { return false }
        let tokens = SQLLexer.lex(statement, driver: .postgres).statements.first?.tokens ?? []
        guard tokens.count > 2 else { return false }
        return switch tokens[2].kind {
        case .string, .dollarBody: true
        default: false
        }
    }

    /// `lead` are the first words of `statement`.
    private static func effect(of statement: String, lead: [String], driver: DriverID?) -> Effect? {
        guard let first = lead.first else { return nil }
        let rest = lead.dropFirst()
        switch first {
        case "BEGIN":
            return .beginsTransaction
        case "START":
            return rest.first == "TRANSACTION" ? .beginsTransaction : nil
        case "COMMIT", "ROLLBACK", "END", "ABORT":
            // ROLLBACK TO ends a savepoint, not the transaction.
            return rest.contains("TO") || opensNextTransaction(lead) ? nil : .endsTransaction
        case "CREATE":
            let kind = rest.first { !["OR", "REPLACE", "GLOBAL", "LOCAL"].contains($0) }
            return kind == "TEMP" || kind == "TEMPORARY" ? .sessionLocal : nil
        case "SET":
            let target = rest.first { $0 != "SESSION" && $0 != "LOCAL" }
            if target == "AUTOCOMMIT" {
                return autocommitEffect(rest.drop { $0 != "AUTOCOMMIT" }.dropFirst().first)
            }
            if target == "NAMES", driver == .mysql, let names = namesOfFullUnicode(statement) { return .setsNames(names) }
            // SET SCHEMA is PostgreSQL's alias for setting search_path
            // (https://www.postgresql.org/docs/current/sql-set.html).
            let isSessionLocal = ["SEARCH_PATH", "SCHEMA", "ROLE", "AUTHORIZATION"].contains(target ?? "")
            return isSessionLocal ? .sessionLocal : .changesSettings
        case "RESET":
            return .changesSettings
        case "LOAD" where driver == .postgres, "LOCK" where driver == .mysql:
            // A module such as auto_explain or pg_hint_plan, and MySQL's LOCK
            // TABLES, under which only the locked tables can be named.
            return .changesSettings
        case "PRAGMA" where statement.contains("="):
            return .changesSettings
        case "ANALYZE" where driver == .sqlite || driver == .libsql:
            // The new statistics are read by this connection at once and by
            // another open one only when the schema changes (observed on
            // SQLite 3.54.1).
            return .changesSettings
        case "USE" where driver == .mysql:
            return .changesDatabase
        case "USE", "ATTACH", "PREPARE", "DECLARE":
            return .sessionLocal
        case "EXECUTE" where driver == .mysql && rest.first == "IMMEDIATE":
            // MariaDB runs the text in the string, which is not read here
            // (https://mariadb.com/docs/server/reference/sql-statements/prepared-statements/execute-immediate).
            return .sessionLocal
        case "SELECT", "WITH":
            // PostgreSQL's SELECT ... INTO TEMP creates a temporary table.
            let all = words(in: statement, limit: .max)
            let createsTemporary = zip(all, all.dropFirst()).contains {
                $0.0 == "INTO" && ($0.1 == "TEMP" || $0.1 == "TEMPORARY")
            }
            return createsTemporary ? .sessionLocal : nil
        default:
            return nil
        }
    }

    /// `statement` written anew when it is a `SET NAMES` for utf8mb4, with or
    /// without a collation, and nil for any other. The app sends every
    /// statement in that character set, so a literal means the same to a
    /// connection that runs it too. Under another one, or `DEFAULT`, the
    /// server reads the bytes of a literal differently
    /// (https://dev.mysql.com/doc/refman/8.4/en/set-names.html).
    private static func namesOfFullUnicode(_ statement: String) -> String? {
        let form = #/\s*SET\s+NAMES\s+['"]?utf8mb4['"]?(?:\s+COLLATE\s+['"]?([A-Za-z0-9_]+)['"]?)?\s*;?\s*/#
        guard let match = statement.wholeMatch(of: form.ignoresCase()) else { return nil }
        return "SET NAMES utf8mb4" + (match.output.1.map { " COLLATE \($0)" } ?? "")
    }

    /// Whether a statement that ends a transaction starts the next one at
    /// once: AND CHAIN does, while AND NO CHAIN (the default) does not.
    private static func opensNextTransaction(_ words: [String]) -> Bool {
        guard let chain = words.firstIndex(of: "CHAIN") else { return false }
        return chain == words.startIndex || words[words.index(before: chain)] != "NO"
    }

    /// MySQL's `SET autocommit`. Turned off, it keeps a transaction open from
    /// the next statement on (https://dev.mysql.com/doc/refman/8.4/en/commit.html),
    /// and a COMMIT or ROLLBACK does not end that: the server opens the next
    /// transaction at once, holding rows another connection cannot see. So the
    /// session stays hidden until autocommit is turned back on, which commits
    /// the open transaction if autocommit was off, and only then
    /// (https://dev.mysql.com/doc/refman/8.4/en/implicit-commit.html).
    private static func autocommitEffect(_ value: String?) -> Effect? {
        switch value {
        case "0", "OFF", "FALSE": .turnsAutocommitOff
        case "1", "ON", "TRUE": .turnsAutocommitOn
        default: nil
        }
    }

    /// The first `limit` words of `text`, upper-cased, skipping comments and
    /// quoted strings and identifiers, so a keyword inside a literal is never
    /// read as one.
    static func words(in text: String, limit: Int) -> [String] {
        let bytes = Array(text.utf8)
        var words: [String] = []
        var start: Int?
        var index = 0

        func isWordByte(_ byte: UInt8) -> Bool {
            byte >= 0x80 || byte == UInt8(ascii: "_")
                || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
                || (byte | 0x20 >= UInt8(ascii: "a") && byte | 0x20 <= UInt8(ascii: "z"))
        }

        // PostgreSQL nests block comments, so `/* a /* b */ USE x */` is one
        // comment there; other engines end it at the first `*/`, which reads
        // the same unless a comment closes early, a case that only ever
        // hides a keyword, never invents one.
        func skipBlockComment(from position: Int) -> Int {
            var cursor = position
            var depth = 1
            while cursor < bytes.count, depth > 0 {
                if bytes[cursor...].starts(with: [UInt8(ascii: "/"), UInt8(ascii: "*")]) {
                    depth += 1
                    cursor += 2
                } else if bytes[cursor...].starts(with: [UInt8(ascii: "*"), UInt8(ascii: "/")]) {
                    depth -= 1
                    cursor += 2
                } else {
                    cursor += 1
                }
            }
            return min(cursor, bytes.count)
        }

        func skip(until terminator: [UInt8], from position: Int) -> Int {
            var cursor = position
            while cursor < bytes.count {
                if bytes[cursor...].starts(with: terminator) { return cursor + terminator.count }
                cursor += 1
            }
            return bytes.count
        }

        while index < bytes.count, words.count < limit {
            let byte = bytes[index]
            if isWordByte(byte) {
                if start == nil { start = index }
                index += 1
                continue
            }
            if let wordStart = start {
                words.append(String(decoding: bytes[wordStart..<index], as: UTF8.self).uppercased())
                start = nil
                continue
            }
            let next = index + 1 < bytes.count ? bytes[index + 1] : 0
            switch byte {
            case UInt8(ascii: "-") where next == UInt8(ascii: "-"):
                index = skip(until: [UInt8(ascii: "\n")], from: index + 2)
            case UInt8(ascii: "/") where next == UInt8(ascii: "*"):
                index = skipBlockComment(from: index + 2)
            case UInt8(ascii: "#") where words.isEmpty:
                // MySQL's line comment; elsewhere `#` is an operator, which
                // never leads a statement.
                index = skip(until: [UInt8(ascii: "\n")], from: index + 1)
            case UInt8(ascii: "'"), UInt8(ascii: "\""), UInt8(ascii: "`"):
                index = skip(until: [byte], from: index + 1)
            default:
                index += 1
            }
        }
        if let wordStart = start, words.count < limit {
            words.append(String(decoding: bytes[wordStart..<index], as: UTF8.self).uppercased())
        }
        return words
    }
}
