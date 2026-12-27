import BerryDriverKit
import CryptoKit
import Foundation

/// The server gets a value calculated here, as `\password` of psql does it:
/// a statement can stand in its log and in `pg_stat_statements`
/// (https://www.postgresql.org/docs/current/sql-alterrole.html), and it
/// stores such a value as it is
/// (https://www.postgresql.org/docs/current/sql-createrole.html).
extension PostgresDialect: PasswordChanging {
    /// `scram_iterations` is new in version 16. A server before version 10
    /// answers `on` or `off` and knows MD5 alone.
    public func passwordMethod(
        for account: AccountInfo, isOwn: Bool, _ server: any ActivityQuerying, scope: AccessScope
    ) async throws -> PasswordMethod {
        let hasIterations = if case .postgres(let version) = scope.product { version >= 160_000 } else { false }
        let iterations = hasIterations ? "current_setting('scram_iterations')" : "NULL"
        let sql = "SELECT current_setting('password_encryption') AS encryption, \(iterations) AS iterations"
        let row = try await rows(sql, server).first
        guard row?.text("encryption") == "scram-sha-256" else { return PasswordMethod(.md5) }
        let count = row?.text("iterations").flatMap { Int($0) } ?? PostgresPassword.defaultIterations
        try SCRAMKeys.requireAccepted(iterations: count)
        return PasswordMethod(.scramSHA256(iterations: count))
    }

    public func passwordStatement(
        for account: AccountInfo, password: String, current: String?, method: PasswordMethod, scope: AccessScope
    ) throws -> String? {
        guard account.kind == .password else { return nil }
        let value: String
        switch method.value {
        case .scramSHA256(let iterations): value = try PostgresPassword.verifier(for: password, iterations: iterations)
        case .md5: value = PostgresPassword.md5(password, username: account.name.name)
        case .nativeHash, .plain: return nil
        }
        return alterUserPasswordSQL(username: account.name.name, password: value, host: nil)
    }
}

/// What PostgreSQL keeps of a password.
enum PostgresPassword {
    /// `SCRAM_SHA_256_DEFAULT_ITERATIONS` in
    /// https://github.com/postgres/postgres/blob/REL_17_STABLE/src/include/common/scram-common.h.
    static let defaultIterations = 4096

    /// `SCRAM-SHA-256$<iterations>:<salt>$<StoredKey>:<ServerKey>`
    /// (`scram_build_secret` in
    /// https://github.com/postgres/postgres/blob/REL_17_STABLE/src/common/scram-common.c).
    /// A password that SASLprep refuses, or of which it leaves nothing, is
    /// taken as it was typed, as libpq and the server do.
    static func verifier(for password: String, iterations: Int, salt: Data = newSalt()) throws -> String {
        let prepared = (try? SASLprep.prepare(password)) ?? ""
        let keys = try SCRAMKeys(
            password: prepared.isEmpty ? password : prepared, salt: salt, iterations: iterations, hash: SHA256.self
        )
        let stored = keys.storedKey.base64EncodedString(), server = keys.serverKey.base64EncodedString()
        return "SCRAM-SHA-256$\(iterations):\(salt.base64EncodedString())$\(stored):\(server)"
    }

    /// 16 bytes, `SCRAM_DEFAULT_SALT_LEN` of the server, from the system's
    /// random number generator.
    static func newSalt() -> Data {
        Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
    }

    /// `md5` and the digest of the password followed by the name
    /// (https://www.postgresql.org/docs/current/catalog-pg-authid.html).
    static func md5(_ password: String, username: String) -> String {
        let digest = Insecure.MD5.hash(data: Data((password + username).utf8))
        return "md5" + digest.map { String(format: "%02x", $0) }.joined()
    }
}
