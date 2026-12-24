import BerryDriverKit

/// One run of a statement, shared by `QueryService`, which sends it, and by
/// its reader, which may stop it, so that the history and the reader say the
/// same of a stopped one.
public final class StatementRun: Sendable {
    private let sql: String
    private let driver: DriverID?
    private let turn = StatementTurn()

    public init(_ sql: String, driver: DriverID?) { (self.sql, self.driver) = (sql, driver) }

    /// Called right before the statement is handed to the driver. False when
    /// it was stopped first, and must not be sent any more.
    func begin() -> Bool { turn.begin() }

    /// Keeps the statement from being sent, or says what a stop can have left
    /// behind. The reader leaves without waiting for the server, so a
    /// statement that was sent can have been carried out, unless it only
    /// reads.
    public func stop() -> ExecutedStatement.Status {
        guard turn.cancel() else { return .notSent }
        return SQLReadProof.isPortablyReadOnly(sql, driver: driver) ? .cancelled : .unconfirmed
    }
}
