import BerryDriverKit

/// A `SQLDialect` for tests of code that generates SQL without a server.
///
/// `quoteIdentifier` wraps a name in double quotes as it is, without doubling
/// a quote inside it, so the SQL a test expects reads exactly as written.
/// Escaping belongs to each real dialect and is checked in its driver's own
/// tests. `limitClause` renders `LIMIT n`. Every other requirement keeps the
/// protocol's default unless a test sets it through `init`, so a requirement
/// added to `SQLDialect` is added here once instead of in every suite that
/// needs a dialect.
public struct TestSQLDialect: SQLDialect {
    public typealias CreateUser = @Sendable (
        _ username: String, _ password: String, _ host: String?
    ) -> String?
    public typealias Grant = @Sendable (
        _ privilege: String, _ target: String, _ username: String, _ host: String?
    ) -> String?

    /// Renders `createUserSQL`. Nil keeps the protocol default, which means
    /// the dialect has no user management.
    public let createUser: CreateUser?
    /// Renders `grantSQL`. Nil keeps the protocol default.
    public let grant: Grant?

    public init(createUser: CreateUser? = nil, grant: Grant? = nil) {
        self.createUser = createUser
        self.grant = grant
    }

    public func quoteIdentifier(_ identifier: String) -> String { "\"\(identifier)\"" }

    public func limitClause(_ limit: Int) -> String { "LIMIT \(limit)" }

    public func createUserSQL(username: String, password: String, host: String?) -> String? {
        createUser?(username, password, host)
    }

    public func grantSQL(privilege: String, on target: String, to username: String, host: String?) -> String? {
        grant?(privilege, target, username, host)
    }
}
