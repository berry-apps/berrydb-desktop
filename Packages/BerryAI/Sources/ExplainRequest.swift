import BerryCore
import BerryDriverKit

/// The text `explain_query` sends for one statement, chosen so that asking
/// for a plan never runs a write.
///
/// PostgreSQL's `EXPLAIN ANALYZE` runs the statement it measures, writes
/// included (https://www.postgresql.org/docs/current/sql-explain.html), on
/// the session's own connection and so inside the user's transaction. MySQL
/// runs the reads of a multiple-table UPDATE or DELETE and left the rows as
/// they were on 8.4.13 and 9.7.4, which its manual does not promise
/// (https://dev.mysql.com/doc/refman/8.4/en/explain.html#explain-analyze).
/// ANALYZE is sent only for a statement proven to be a read, while no
/// transaction is open; every other statement gets the plan the server
/// estimates.
///
/// The text does not show what a stored function does. An analyzed read that
/// calls one that writes is not recognised, and MySQL can call one in a
/// subquery even for a plain EXPLAIN
/// (https://dev.mysql.com/doc/refman/8.4/en/derived-tables.html).
struct ExplainRequest: Equatable {
    enum AnalyzeRefusal: Equatable {
        case write
        case notProvenRead
        case openTransaction

        /// What the model is told.
        var message: String {
            switch self {
            case .write:
                "writes are not executed for a plan; estimated plan returned"
            case .notProvenRead:
                "only a statement proven to be a read is executed for a plan; estimated plan returned"
            case .openTransaction:
                "statements are not executed for a plan while the session has an open transaction or autocommit off; "
                    + "estimated plan returned"
            }
        }
    }

    let sql: String
    /// The server runs the statement to measure its plan.
    let runsStatement: Bool
    /// Why the statement is not analyzed although the caller asked for it.
    let analyzeRefusal: AnalyzeRefusal?

    init?(statement: String, analyze: Bool, on session: Session) {
        self.init(
            statement: statement, analyze: analyze, dialect: session.dialect, driver: session.config.driver,
            state: SessionStateTracker.shared.state(for: session.id)
        )
    }

    /// Nil when `statement` is not exactly one statement that has a plan, or
    /// when an EXPLAIN of it could do more than plan it.
    init?(
        statement: String, analyze: Bool, dialect: any SQLDialect, driver: DriverID, state: SessionStateTracker.State
    ) {
        let estimate = "\(dialect.explainPrefix(analyze: false)) \(statement)"
        guard SQLExplain.opensPlannedStatement(statement, driver: driver), Self.isOneRead(estimate, driver: driver)
        else { return nil }
        guard analyze else {
            self.init(sql: estimate)
            return
        }
        let measured = "\(dialect.explainPrefix(analyze: true)) \(statement)"
        guard ReadOnlyStatement.isReadOnlySQL(statement, driver: driver), Self.isOneRead(measured, driver: driver) else {
            self.init(sql: estimate, analyzeRefusal: Self.writes(statement, driver: driver) ? .write : .notProvenRead)
            return
        }
        // SQLite has one form, which never runs the statement
        // (https://www.sqlite.org/eqp.html).
        guard measured != estimate else {
            self.init(sql: estimate)
            return
        }
        // Only what the user's COMMIT decides on counts. A temporary table or
        // a setting is on the connection the plan is made on, and measuring
        // a read leaves it as it was.
        guard !state.hasOpenTransaction, !state.isAutocommitOff else {
            self.init(sql: estimate, analyzeRefusal: .openTransaction)
            return
        }
        self.init(sql: measured, runsStatement: true)
    }

    private init(sql: String, runsStatement: Bool = false, analyzeRefusal: AnalyzeRefusal? = nil) {
        self.sql = sql
        self.runsStatement = runsStatement
        self.analyzeRefusal = analyzeRefusal
    }

    /// One statement, which the classifier reads in one way and finds
    /// nothing but a read in. An EXPLAIN that only plans a write is one.
    private static func isOneRead(_ sql: String, driver: DriverID) -> Bool {
        DangerGuard.classify(sql, driver: driver).map(\.effect) == [.read]
    }

    private static func writes(_ statement: String, driver: DriverID) -> Bool {
        DangerGuard.classify(statement, driver: driver).contains { operation in
            switch operation.effect {
            case .read, .lockingRead, .unknown: false
            default: true
            }
        }
    }
}
