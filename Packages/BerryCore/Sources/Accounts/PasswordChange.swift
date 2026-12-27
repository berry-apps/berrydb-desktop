import BerryDriverKit

/// The change of one account's password, as it is shown before anybody has
/// typed the new one.
public struct PasswordChange: Sendable {
    public let account: AccountInfo
    public let scope: AccessScope
    public let method: PasswordMethod
    /// The statement with the mask where the passwords stand. It is built
    /// from the mask and never from a password.
    public let preview: String

    /// The connection signed in with this account.
    public var isOwn: Bool { scope.signIn == account.name }

    public init?(account: AccountInfo, scope: AccessScope, method: PasswordMethod, dialect: any PasswordChanging) throws {
        let sql = try dialect.passwordStatement(for: account, password: "x", current: "x", method: method, scope: scope)
        guard let sql else { return nil }
        self.account = account
        self.scope = scope
        self.method = method
        preview = DesignStatement(sql: sql).display
    }

    /// No answer came, so the server may have made the change or not.
    public struct OutcomeUnknown: Error {
        public let reason: String
    }

    /// Changes the password, asking first where the connection's protection
    /// does. Returns false when that was declined. An error has no password
    /// in its text, also where the server quoted the statement.
    ///
    /// Nothing is sent a second time: after a lost connection the first
    /// attempt may have been carried out, which is `OutcomeUnknown`.
    public func apply(
        _ password: String, on session: Session, presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async throws -> Bool {
        let session = session.requiring(database: account.name.database)
        // Asked before the approval, and before a transaction is looked for:
        // it reads the session's settings.
        let dialect = await UserDesign.dialect(for: session)
        if method.value == .plain, let reason = dialect.passwordRejection(password) { throw DriverError.unsupported(reason) }
        let current = method.needsCurrent ? session.config.password : nil
        guard let changing = dialect as? any PasswordChanging,
              let sql = try changing.passwordStatement(for: account, password: password, current: current, method: method, scope: scope)
        else { throw DriverError.unsupported("The password of this account cannot be changed here.") }
        try await TransactionScope.checkAccountChange(on: session)
        guard let authorization = await QueryService.authorize([sql], on: session, presenter: presenter) else { return false }
        defer { authorization.finish() }
        do {
            try await TransactionScope.runAccountChange([sql], on: session, authorization: authorization)
        } catch {
            let driver = session.config.driver
            func clean(_ message: String) -> String { SQLSecretRedactor.redact(message: message, of: [sql], driver: driver) }
            if session.mayHaveApplied(error) { throw OutcomeUnknown(reason: clean(error.localizedDescription)) }
            guard case let DriverError.queryFailed(message, code, _) = error else { throw error }
            // The other fields can quote the statement as well.
            throw DriverError.queryFailed(message: clean(message), code: code)
        }
        if isOwn { session.config.changePassword(to: password) }
        return true
    }
}

extension AccountDirectory {
    /// What changing the password of `account` takes. Nil for an account
    /// without a password on the server.
    public func passwordChange(
        of account: AccountInfo, in listing: AccountListing, on session: Session
    ) async throws -> PasswordChange? {
        let scope = listing.scope
        return try await reading(session) { dialect, server in
            guard let changing = dialect as? any PasswordChanging else { return nil }
            let method = try await changing.passwordMethod(
                for: account, isOwn: scope.signIn == account.name, server, scope: scope
            )
            return try PasswordChange(account: account, scope: scope, method: method, dialect: changing)
        }
    }
}
