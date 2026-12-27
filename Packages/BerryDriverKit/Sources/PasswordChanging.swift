/// How a server takes the new password of one account.
public struct PasswordMethod: Sendable, Hashable {
    /// What the statement holds in place of the password.
    public enum Value: Sendable, Hashable {
        /// A SCRAM-SHA-256 verifier, from which nobody can sign in.
        case scramSHA256(iterations: Int)
        /// PostgreSQL's MD5 over the password and the account's name.
        case md5
        /// The hash of `mysql_native_password`, SHA-1 applied twice.
        case nativeHash
        /// The password itself: the server checks it against its rules and
        /// makes its own hash.
        case plain
    }

    public var value: Value
    /// The authentication plugin the account signs in with, for a statement
    /// that would otherwise change it.
    public var plugin: String?
    /// The account changes its own password and has to give the current one.
    public var needsCurrent: Bool

    public init(_ value: Value, plugin: String? = nil, needsCurrent: Bool = false) {
        self.value = value
        self.plugin = plugin
        self.needsCurrent = needsCurrent
    }
}

/// A dialect that can change the password of an account that exists. Found
/// with `as? any PasswordChanging`.
public protocol PasswordChanging: AccountReading {
    /// Asks the server how it takes a password for `account`. `isOwn` when
    /// the connection signed in with that account.
    func passwordMethod(
        for account: AccountInfo, isOwn: Bool, _ server: any ActivityQuerying, scope: AccessScope
    ) async throws -> PasswordMethod

    /// The one statement that sets `password`, or nil when `account` keeps
    /// none or when `passwordRejection` has a reason. `current` is the
    /// password `method` asks for. Throws when the task is cancelled while a
    /// verifier is calculated.
    func passwordStatement(
        for account: AccountInfo, password: String, current: String?, method: PasswordMethod, scope: AccessScope
    ) throws -> String?
}
