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
        guard Self.opensLikeAPlannedStatement(statement, driver: driver), Self.isOneRead(estimate, driver: driver)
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

    /// The first words of the statements an engine plans under EXPLAIN
    /// (https://www.postgresql.org/docs/current/sql-explain.html,
    /// https://dev.mysql.com/doc/refman/8.4/en/explain.html).
    ///
    /// A list of what may follow, because what else may is the danger:
    /// `ANALYZE UPDATE …`, `(ANALYZE) UPDATE …` and `("analyze") UPDATE …`
    /// after `EXPLAIN` read as its options, and the server runs the UPDATE.
    /// PRAGMA is left out because SQLite applies some while it compiles
    /// them: `EXPLAIN QUERY PLAN PRAGMA foreign_keys = ON` turns the setting
    /// on (observed on SQLite 3.54.0,
    /// https://www.sqlite.org/pragma.html).
    private static let plannedLeads: Set<String> = [
        "SELECT", "WITH", "VALUES", "TABLE", "INSERT", "REPLACE", "UPDATE", "DELETE", "MERGE",
        "CREATE", "REFRESH", "DECLARE", "EXECUTE",
    ]
    /// The leads of a query in parentheses. PostgreSQL reserves both words,
    /// so neither can name an option of EXPLAIN there
    /// (https://www.postgresql.org/docs/current/sql-keywords-appendix.html).
    private static let parenthesizedLeads: Set<String> = ["SELECT", "WITH"]

    private static func opensLikeAPlannedStatement(_ statement: String, driver: DriverID) -> Bool {
        guard let tokens = SQLLexer.lex(statement, driver: driver).statements.first?.tokens,
              let lead = tokens.first(where: { $0.kind != .punctuation("(") }), lead.kind == .word
        else { return false }
        let leads = tokens.first?.kind == .punctuation("(") ? parenthesizedLeads : plannedLeads
        let word = lead.text(in: statement).uppercased()
        return leads.contains(word) && (word != "EXECUTE" || hasOnlyLiteralParameters(tokens, in: statement))
    }

    /// PostgreSQL computes the parameters of a prepared statement to plan
    /// it, without ANALYZE too: `EXPLAIN EXECUTE saved(nextval('s'))`
    /// advances the sequence (observed on PostgreSQL 16). A call, a cast or
    /// an operator can run a function, so only literals and their signs may
    /// follow the name.
    private static func hasOnlyLiteralParameters(_ tokens: [SQLToken], in statement: String) -> Bool {
        tokens.indices.dropFirst(2).allSatisfy { index in
            switch tokens[index].kind {
            case .number, .string:
                true
            case .punctuation("("), .punctuation(")"), .punctuation(","), .punctuation("."), .punctuation(";"):
                true
            case .punctuation("-"), .punctuation("+"):
                [.punctuation("("), .punctuation(",")].contains(tokens[index - 1].kind)
            case .word:
                ["NULL", "TRUE", "FALSE"].contains(tokens[index].text(in: statement).uppercased())
            default:
                false
            }
        }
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
