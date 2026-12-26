import BerryDriverKit

/// The server gets the password itself, so that it checks it against its
/// policy. It would take a hash, but not for a login under the policy, and
/// Microsoft advises against it for changing a password
/// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-login-transact-sql).
extension SQLServerDialect: PasswordChanging {
    /// Whoever may alter any login or user sets a password without the old
    /// one; for one's own the old one is enough.
    public func passwordMethod(
        for account: AccountInfo, isOwn: Bool, _ server: any ActivityQuerying, scope: AccessScope
    ) async throws -> PasswordMethod {
        guard isOwn else { return PasswordMethod(.plain) }
        let question = if let database = account.name.database {
            "HAS_PERMS_BY_NAME(QUOTENAME(\(stringLiteral(database))), 'DATABASE', 'ALTER ANY USER')"
        } else {
            "HAS_PERMS_BY_NAME(NULL, NULL, 'ALTER ANY LOGIN')"
        }
        let isFree = try await rows("SELECT \(question) AS allowed", server).first?.flag("allowed") == true
        return PasswordMethod(.plain, needsCurrent: !isFree)
    }

    /// A user that signs in to its database without a login is altered in
    /// that database
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-user-transact-sql).
    public func passwordStatement(
        for account: AccountInfo, password: String, current: String?, method: PasswordMethod, scope: AccessScope
    ) -> String? {
        guard account.kind == .password, method.value == .plain, passwordRejection(password) == nil else { return nil }
        let word = account.name.database == nil ? "LOGIN" : "USER"
        let statement = "ALTER \(word) \(quoteIdentifier(account.name.name)) WITH PASSWORD = \(plainQuotedString(password))"
        guard method.needsCurrent, let current else { return statement }
        return "\(statement) OLD_PASSWORD = \(plainQuotedString(current))"
    }
}
