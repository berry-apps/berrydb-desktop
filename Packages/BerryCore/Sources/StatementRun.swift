import BerryDriverKit
import Synchronization

/// One run of a statement, shared by `QueryService`, which sends it, and by
/// its reader, which may stop it, so that the history and the reader say the
/// same of a stopped one.
public final class StatementRun: Sendable {
    /// What a stop can leave behind.
    private enum Effect {
        case nothing
        /// Nothing, once the server says that it ended the statement, which
        /// is then the status. Until then it can have been carried out.
        case undone(ExecutedStatement.Status)
        case unknown
    }

    private struct State {
        /// Nil until the statement is handed to the driver.
        var statement: (sql: String, driver: DriverID?)?
        /// Read from the text when the statement is stopped, and once.
        var effect: Effect?
        var endsWhenFull = false
        /// The reader did not wait for how the statement ended.
        var isLeft = false
        var status: ExecutedStatement.Status?
    }

    private let turn = StatementTurn()
    private let state = Mutex(State())
    /// The user's open transaction is gone with the statement.
    let hasUndoneTransaction = Atomic(false)
    /// Where the statement ran, once it has ended.
    let database = Mutex(StatementDatabase.unknown)

    public init() {}

    // MARK: The sender's side

    /// Called right before the statement is handed to the driver. False when
    /// it was stopped first, and must not be sent any more.
    func begin(_ sql: String, driver: DriverID?) -> Bool {
        // The only server that ends a full result early. What follows a query
        // in its batch would not run.
        let endsWhenFull = driver == .sqlserver && SingleQuery(sql, driver: driver)?.mayLeadOn == false
        return state.withLock {
            guard !turn.isCancelled else { return false }
            $0.statement = (sql, driver)
            $0.endsWhenFull = endsWhenFull
            return true
        }
    }

    /// Lets the first stream that `body` makes be stopped by this run.
    func handOver<T>(_ body: () -> T) -> T { StatementTurn.$offered.withValue(turn, operation: body) }

    /// Records that the statement was carried out, unless its reader left
    /// before that. Returns what holds.
    @discardableResult
    func succeed() -> ExecutedStatement.Status { settle(as: .success) }

    // MARK: The reader's side

    /// The reader keeps no more rows (`StatementTurn.fill()`).
    public func fill() {
        if state.withLock({ $0.endsWhenFull }) { turn.fill() }
    }

    /// Asks the driver to end the statement, and only this one. True when it
    /// is worth waiting for how it ends: not for a read, and not where the
    /// driver cannot end it on the server.
    func stop() -> Bool {
        turn.cancel()
        if state.withLock({ $0.status != nil }) { return true }
        if case .nothing? = effect { return false }
        return wasSent
    }

    var wasSent: Bool { turn.wasSent }

    /// Whether the server has not got the statement. After a stop it does not
    /// get it any more either.
    var isUnsent: Bool { state.withLock { $0.statement == nil } || turn.isUnsent }

    /// Stops the statement for a reader that does not wait for its end.
    func leave() {
        turn.cancel()
        state.withLock { $0.isLeft = true }
    }

    /// What is known of the stopped statement. Whoever asks first settles it.
    func cancellation() -> ExecutedStatement.Status {
        guard let effect, !turn.isUnsent else { return settle(as: .notCarriedOut) }
        let isLeft = state.withLock { $0.isLeft }
        return switch effect {
        case .nothing: settle(as: .cancelled)
        case .undone(let status) where !isLeft: settle(as: status)
        case .undone, .unknown: settle(as: .unconfirmed)
        }
    }

    private func settle(as status: ExecutedStatement.Status) -> ExecutedStatement.Status {
        state.withLock {
            let settled = $0.status ?? status
            $0.status = settled
            return settled
        }
    }

    // MARK: What a statement can do

    private var effect: Effect? {
        let (known, statement) = state.withLock { ($0.effect, $0.statement) }
        guard known == nil, let statement else { return known }
        let effect = Self.effect(of: statement.sql, driver: statement.driver)
        state.withLock { $0.effect = effect }
        return effect
    }

    /// PostgreSQL and SQLite undo a statement they end
    /// (https://www.postgresql.org/docs/current/tutorial-transactions.html,
    /// https://www.sqlite.org/c3ref/interrupt.html). So does SQL Server, but
    /// its driver cannot tell one that was ended from one that was finished.
    /// MySQL keeps the rows a table without transactions had changed by then
    /// (https://dev.mysql.com/doc/refman/8.4/en/kill.html). A procedure or a
    /// batch can hold several statements, of which the first ones stay. A
    /// query counts as a read also when it calls a function that a user wrote
    /// and that changes data, since its text does not show that.
    private static func effect(of sql: String, driver: DriverID?) -> Effect {
        if SQLReadProof.isPortablyReadOnly(sql, driver: driver) { return .nothing }
        guard let driver, [.postgres, .sqlite, .sqlserver].contains(driver) else { return .unknown }
        let reading = SQLLexer.lex(sql, driver: driver)
        var steps = 0
        guard !SQLStatementClassifier.isAmbiguous(reading, driver: driver, steps: &steps),
              !SQLReadProof.mayActOutside(reading, driver: driver)
        else { return .unknown }
        // Such as a read of a column that is named like a statement.
        if let query = SingleQuery(sql, driver: driver), !query.mayLeadOn, !query.words.contains("INTO") {
            return .undone(.cancelled)
        }
        guard driver != .sqlserver,
              let change = SingleQuery(sql, driver: driver, leads: ["INSERT", "UPDATE", "DELETE", "MERGE"]),
              !change.mayLeadOn
        else { return .unknown }
        return .undone(.notCarriedOut)
    }
}
