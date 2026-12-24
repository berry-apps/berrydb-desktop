import BerryCore
import BerryDriverKit

/// The text `explain_query` sends for one statement, chosen so that asking
/// for a plan never runs a write.
///
/// PostgreSQL's `EXPLAIN ANALYZE` runs the statement it measures, writes
/// included (https://www.postgresql.org/docs/current/sql-explain.html). MySQL
/// runs the reads of a multiple-table UPDATE or DELETE and left the rows as
/// they were on 8.4.13 and 9.7.4, which its manual does not promise
/// (https://dev.mysql.com/doc/refman/8.4/en/explain.html#explain-analyze).
/// ANALYZE is sent only for a statement proven to be a read, and only over the
/// session's read-only connection, since the text does not show what a stored
/// function does: there the server refuses one that writes. Every other
/// statement gets the plan the server estimates.
///
/// MySQL can call a stored function in a subquery even for a plain EXPLAIN
/// (https://dev.mysql.com/doc/refman/8.4/en/derived-tables.html), which is not
/// recognised. It runs on the connection that makes the plan, never in the
/// user's transaction.
struct ExplainRequest: Equatable {
    enum AnalyzeRefusal: Equatable {
        case write
        case notProvenRead
        case openTransaction
        /// The session holds something the read-only connection does not see.
        case sessionState
        case noReadOnlyConnection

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
            case .sessionState:
                "statements are executed for a plan only on a separate read-only connection, which does not see this "
                    + "session's temporary tables and settings; estimated plan returned"
            case .noReadOnlyConnection:
                "statements are executed for a plan only on a read-only connection, and none is available; "
                    + "estimated plan returned"
            }
        }
    }

    /// What asks for the estimated plan, by way of `PlanRouter`.
    let estimate: PlanSteps
    /// What has the server run the statement and measure it. Nil when that is
    /// not to happen.
    let measured: PlanSteps?
    /// Why the statement is not analyzed although the caller asked for it.
    let analyzeRefusal: AnalyzeRefusal?

    /// Nil when `statement` is not exactly one statement that has a plan, or
    /// when asking for its plan could do more than plan it.
    init?(statement: String, analyze: Bool, on session: Session) {
        let driver = session.config.driver
        guard let estimate = try? QueryService.planSteps(for: statement, on: session),
              estimate.switchesSession || Self.isPlannedOnly(statement, by: estimate, driver: driver)
        else { return nil }
        // An engine with one form, which never runs the statement, answers a
        // request to analyze with it (https://www.sqlite.org/eqp.html).
        guard analyze, session.dialect.planSupport.actualForReads else {
            self.init(estimate: estimate)
            return
        }
        guard ReadOnlyStatement.isReadOnlySQL(statement, driver: driver),
              let measured = try? QueryService.planSteps(for: statement, kind: .actual, on: session),
              Self.isOneRead(measured.plan, driver: driver)
        else {
            self.init(
                estimate: estimate, analyzeRefusal: Self.writes(statement, driver: driver) ? .write : .notProvenRead
            )
            return
        }
        let tracker = SessionStateTracker.shared
        let state = tracker.state(for: session.id)
        if state.hasOpenTransaction || state.isAutocommitOff {
            self.init(estimate: estimate, analyzeRefusal: .openTransaction)
        } else if state.hasSessionLocalState || tracker.hasChangedSettings(sessionID: session.id) {
            self.init(estimate: estimate, analyzeRefusal: .sessionState)
        } else {
            self.init(estimate: estimate, measured: measured)
        }
    }

    private init(estimate: PlanSteps, measured: PlanSteps? = nil, analyzeRefusal: AnalyzeRefusal? = nil) {
        self.estimate = estimate
        self.measured = measured
        self.analyzeRefusal = analyzeRefusal
    }

    /// The same request without the run, once no read-only connection was
    /// found for it.
    func estimated(because refusal: AnalyzeRefusal) -> ExplainRequest {
        ExplainRequest(estimate: estimate, analyzeRefusal: refusal)
    }

    private static func isPlannedOnly(_ statement: String, by steps: PlanSteps, driver: DriverID) -> Bool {
        SQLExplain.opensPlannedStatement(statement, driver: driver) && isOneRead(steps.plan, driver: driver)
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

extension SidePlanRefused {
    /// What the model is told when no plan is made.
    var toolMessage: String {
        switch self {
        case .sessionState:
            "No plan was made: this session chose a database or schema (USE, search_path), or has temporary tables or "
                + "changed settings. Plans are made on a separate connection, which could read the statement "
                + "differently. Explain in the editor can show it. If USE is all that was run, on MySQL or MariaDB, "
                + "a SELECT in the editor lets the app read the current database, and a plan can be made again."
        case .statement:
            "No plan was made: only the session's own connection can plan this statement. "
                + "Explain in the editor can show it."
        case .noConnection:
            "No plan was made: plans are made on a separate connection, and none to this session's database is "
                + "available. Explain in the editor can show it."
        }
    }
}
