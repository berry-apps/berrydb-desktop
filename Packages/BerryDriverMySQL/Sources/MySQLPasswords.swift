import BerryDriverKit
import CryptoKit
import Foundation

extension MySQLDialect: PasswordChanging {
    /// MySQL gets the password itself. Its own rules, `validate_password`
    /// and the password history, need it, and it keeps the text out of its
    /// logs (https://dev.mysql.com/doc/refman/8.4/en/password-logging.html).
    ///
    /// MariaDB does not: its general log holds the statement as it was sent
    /// (https://jira.mariadb.org/browse/MDEV-35902). So it gets the hash that
    /// `mysql_native_password` stores, except where a password validation
    /// plugin is active, which refuses a hash
    /// (https://mariadb.com/kb/en/server-system-variables/#strict_password_validation).
    /// For another plugin the server has to make the hash.
    public func passwordMethod(
        for account: AccountInfo, isOwn: Bool, _ server: any ActivityQuerying, scope: AccessScope
    ) async throws -> PasswordMethod {
        let row = try await self.row(of: account.name, server, scope: scope)
        let plugin = row?.text("plugin") ?? ""
        if scope.product == .mariadb {
            guard ["", Self.nativePlugin].contains(plugin), try await !validatesPasswords(server) else { return PasswordMethod(.plain) }
            return PasswordMethod(.nativeHash)
        }
        var needsCurrent = false
        if isOwn {
            // Per account `Y` or `N`, and NULL for what the server says
            // (https://dev.mysql.com/doc/refman/8.4/en/password-management.html#password-reverification-policy).
            if let ofAccount = row?.text("needs_current") {
                needsCurrent = ofAccount.uppercased() == "Y"
            } else {
                let sql = "SHOW GLOBAL VARIABLES WHERE Variable_name = 'password_require_current'"
                needsCurrent = try await rows(sql, server).first?.text("value")?.uppercased() == "ON"
            }
        }
        return PasswordMethod(.plain, plugin: Self.namedPlugins.contains(plugin) ? plugin : nil, needsCurrent: needsCurrent)
    }

    private static let nativePlugin = "mysql_native_password"
    private static let namedPlugins: Set<String> = [nativePlugin, "caching_sha2_password", "sha256_password"]

    /// `Password_require_current` is new in MySQL 8.0.13. Where the inner
    /// query does not find it, it finds the outer one of the same name.
    private func row(of account: AccountName, _ server: any ActivityQuerying, scope: AccessScope) async throws -> AccountRow? {
        let sql = """
            SELECT u.plugin AS plugin,
                   (SELECT Password_require_current FROM mysql.user i WHERE i.User = u.User AND i.Host = u.Host) AS needs_current
            FROM mysql.user u CROSS JOIN (SELECT NULL AS Password_require_current) missing
            WHERE u.User = \(stringLiteral(account.name)) AND u.Host = \(stringLiteral(account.host ?? ""))
            """
        return try await grantTable(sql, server, reader: scope.reader.text).first
    }

    /// https://mariadb.com/kb/en/password-validation-plugins/
    private func validatesPasswords(_ server: any ActivityQuerying) async throws -> Bool {
        let sql = """
            SELECT COUNT(*) AS found FROM information_schema.PLUGINS
            WHERE PLUGIN_TYPE = 'PASSWORD VALIDATION' AND PLUGIN_STATUS = 'ACTIVE'
            """
        return try await rows(sql, server).first?.flag("found") == true
    }

    /// On MySQL `IDENTIFIED BY` without a plugin moves the account to the
    /// server's default one
    /// (https://dev.mysql.com/doc/refman/8.4/en/alter-user.html), which an
    /// old client may not know, so the statement names the plugin.
    ///
    /// On MariaDB `ALTER USER` drops every other way the account can sign in,
    /// such as `unix_socket`, and `SET PASSWORD` sets the password alone
    /// (https://mariadb.com/kb/en/set-password/).
    public func passwordStatement(
        for account: AccountInfo, password: String, current: String?, method: PasswordMethod, scope: AccessScope
    ) -> String? {
        guard account.kind == .password, !account.hasEmptyHost else { return nil }
        let name = quotedUserAt(account.name.name, account.name.host)
        if case .nativeHash = method.value { return "SET PASSWORD FOR \(name) = '\(Self.nativeHash(password))'" }
        guard method.value == .plain, passwordRejection(password) == nil else { return nil }
        if scope.product == .mariadb { return "SET PASSWORD FOR \(name) = PASSWORD(\(plainQuotedString(password)))" }
        let plugin = method.plugin.map { " WITH \($0)" } ?? ""
        let statement = "ALTER USER \(name) IDENTIFIED\(plugin) BY \(plainQuotedString(password))"
        guard method.needsCurrent, let current else { return statement }
        guard passwordRejection(current) == nil else { return nil }
        return "\(statement) REPLACE \(plainQuotedString(current))"
    }

    /// `*` and SHA-1 of the SHA-1 of the password, as `PASSWORD()` returns it
    /// (https://mariadb.com/kb/en/password/).
    static func nativeHash(_ password: String) -> String {
        let once = Data(Insecure.SHA1.hash(data: Data(password.utf8)))
        return "*" + Insecure.SHA1.hash(data: once).map { String(format: "%02X", $0) }.joined()
    }
}
