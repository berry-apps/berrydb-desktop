import BerryDriverKit

/// A `SQLDialect` for tests of code that generates SQL without a server.
///
/// `quoteIdentifier` wraps a name in double quotes as it is, without doubling
/// a quote inside it, so the SQL a test expects reads exactly as written.
/// Escaping belongs to each real dialect. `limitClause` renders `LIMIT n`.
/// `stringLiteral` and `plainQuotedString` write the standard `'…'` with
/// `'` doubled, and `likePattern` escapes with an `ESCAPE` clause, as SQLite
/// does. A plan is asked for with `EXPLAIN`. `transactions`, `createUserSQL`, `dropUserSQL`, `grantSQL`,
/// `grantOptions` and `processListSQL` can be set through `init`, `transactions` being SQLite's
/// plain statements otherwise; every other requirement keeps the protocol's
/// default, so a requirement added to `SQLDialect` is added here once instead
/// of in every suite that needs a dialect.
public struct TestSQLDialect: SQLDialect {
    public typealias CreateUser = @Sendable (
        _ username: String, _ password: String, _ host: String?
    ) -> String?
    public typealias DropUser = @Sendable (_ username: String, _ host: String?) -> String?
    public typealias Grant = @Sendable (
        _ privilege: String, _ target: String, _ username: String, _ host: String?
    ) -> String?

    /// Renders `createUserSQL`. Nil keeps the protocol default, which means
    /// the dialect has no user management.
    public let createUser: CreateUser?
    /// Renders `dropUserSQL`. Nil keeps the protocol default.
    public let dropUser: DropUser?
    /// Renders `grantSQL`. Nil keeps the protocol default.
    public let grant: Grant?
    private let options: [GrantOption]
    public let transactions: TransactionDialect
    private let processList: String?

    public init(
        transactions: TransactionDialect = .sqlite, createUser: CreateUser? = nil, dropUser: DropUser? = nil,
        grant: Grant? = nil, grantOptions: [GrantOption] = [], processList: String? = nil
    ) {
        self.transactions = transactions
        self.createUser = createUser
        self.dropUser = dropUser
        self.grant = grant
        options = grantOptions
        self.processList = processList
    }

    public func grantOptions() -> [GrantOption] { options }

    public func processListSQL() -> String? { processList }

    public var planSupport: PlanSupport { PlanSupport(estimated: true, actualForReads: false) }

    /// `EXPLAIN` before the statement.
    public func planSteps(for request: PlanRequest) throws -> PlanSteps {
        guard request.kind == .estimated else { throw PlanRequestRefused.unsupported(request.kind) }
        return PlanSteps(plan: "EXPLAIN \(request.statement)", format: .postgresText)
    }

    public func quoteIdentifier(_ identifier: String) -> String { "\"\(identifier)\"" }

    public func limitClause(_ limit: Int) -> String { "LIMIT \(limit)" }

    /// `'…'` with `'` doubled, the standard SQL string literal.
    public func stringLiteral(_ s: String) -> String { SQLQuoting.quoted(s, open: "'", close: "'") }

    public func plainQuotedString(_ s: String) -> String { stringLiteral(s) }

    public func likePattern(_ value: String, match: LikeMatch) -> LikePattern? {
        likePatternWithEscapeClause(value, match: match)
    }

    public func createUserSQL(username: String, password: String, host: String?) -> String? {
        createUser?(username, password, host)
    }

    public func dropUserSQL(username: String, host: String?) -> String? { dropUser?(username, host) }

    public func grantSQL(privilege: String, on target: String, to username: String, host: String?) -> String? {
        grant?(privilege, target, username, host)
    }
}
