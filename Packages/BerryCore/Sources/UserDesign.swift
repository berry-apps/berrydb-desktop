import BerryDriverKit
import Foundation

/// Declarative new-user definition for the user designer
/// Mirrors `TableDesign`'s shape: the
/// form edits this model, the dialect renders DDL, the SQL preview is ALWAYS
/// shown before applying, and apply runs through the single QueryService
/// path.
///
/// v1 scope: create only (no edit-existing-user mode — password rotation and
/// per-grant revoke are separate per-row actions in the user list, not part
/// of this sheet), database-level grants only (no per-table/per-column, no
/// role membership).
public struct UserGrantDesign: Sendable, Equatable, Identifiable {
    public var id = UUID()
    public var privilege: String
    public var database: String

    public init(id: UUID = UUID(), privilege: String = "", database: String = "") {
        self.id = id
        self.privilege = privilege
        self.database = database
    }
}

/// One statement of a user design: the text the server runs and the text a
/// screen may show.
public struct DesignStatement: Sendable, Equatable {
    public let sql: String
    /// `sql` with the password masked.
    public let display: String

    /// The dialects quote for one engine each, and none is named here: the
    /// redactor then reads the text by every engine's rules and masks what
    /// any of them would call the password.
    init(sql: String) {
        self.sql = sql
        display = SQLSecretRedactor.redact(sql, driver: nil)
    }
}

public struct UserDesign: Sendable, Equatable {
    public var username: String
    public var password: String
    /// MySQL only (`` `user`@`host` ``) — ignored by dialects with no host-scoped
    /// user concept (Postgres). `nil`/empty defaults to `%` at the dialect level.
    public var host: String
    public var grants: [UserGrantDesign]

    public init(
        username: String = "",
        password: String = "",
        host: String = "",
        grants: [UserGrantDesign] = []
    ) {
        self.username = username
        self.password = password
        self.host = host
        self.grants = grants
    }

    public var isValid: Bool {
        !username.trimmingCharacters(in: .whitespaces).isEmpty
            && !password.isEmpty
            && grants.allSatisfy { grant in
                !grant.privilege.trimmingCharacters(in: .whitespaces).isEmpty
                    && !grant.database.trimmingCharacters(in: .whitespaces).isEmpty
            }
    }

    /// Why `dialect` cannot create this user as designed, or nil when it can.
    public func rejection(dialect: any SQLDialect) -> String? {
        dialect.passwordRejection(password)
    }

    /// Empty when the dialect builds no `CREATE USER`, the grants included:
    /// a GRANT for an account that was never created fails, or on MariaDB
    /// without `NO_AUTO_CREATE_USER` in its `sql_mode` creates the account
    /// with no password (https://mariadb.com/kb/en/sql-mode/).
    public func statements(dialect: any SQLDialect) -> [DesignStatement] {
        let effectiveHost = host.trimmingCharacters(in: .whitespaces).isEmpty ? nil : host
        guard let create = dialect.createUserSQL(username: username, password: password, host: effectiveHost) else {
            return []
        }
        var result = [create]
        for grant in grants {
            if let sql = dialect.grantSQL(
                privilege: grant.privilege, on: grant.database, to: username, host: effectiveHost
            ) {
                result.append(sql)
            }
        }
        return result.map(DesignStatement.init(sql:))
    }

    /// `session.dialect` fitted to how the session reads a quoted string
    /// now: the dialect's `quotingSettingsSQL` runs on the session, which
    /// holds one connection, the one the user statements then run on. A
    /// failed read leaves the setting unknown, and a dialect then refuses
    /// a password whose quoting depends on it.
    public static func dialect(for session: Session) async -> any SQLDialect {
        guard let sql = session.dialect.quotingSettingsSQL() else { return session.dialect }
        var value: BerryValue?
        do {
            for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
                if case .rows(let batch) = event, value == nil { value = batch.first?.first }
            }
        } catch {
            value = nil
        }
        return session.dialect.adjustedForQuotingSettings(value)
    }

    /// Runs the generated DDL through the single SQL path, approved as one
    /// request, in a transaction as `TableDesign.apply` does. MySQL commits
    /// CREATE USER and GRANT each on its own
    /// (https://dev.mysql.com/doc/refman/8.4/en/implicit-commit.html), so a
    /// user whose GRANT failed exists. The prompt shows the statements
    /// with the password masked. The statements are built with
    /// `dialect(for:)`, read again here. When `previewed` is given and the
    /// statements differ from it, because the session's settings changed
    /// after the preview was built, nothing runs: the statements shown in
    /// the designer must be the ones that run.
    @discardableResult
    public func apply(
        on session: Session, previewed: [DesignStatement]? = nil, authorization: WriteAuthorization? = nil
    ) async throws -> Int {
        let dialect = await Self.dialect(for: session)
        // An empty run returns 0, which a caller reports as success, so a
        // refused design throws instead.
        if let reason = rejection(dialect: dialect) { throw DriverError.unsupported(reason) }
        let statements = statements(dialect: dialect)
        if let previewed, previewed != statements {
            throw DriverError.unsupported(
                "The session's settings changed after the statements were shown. Review them again."
            )
        }
        let sqls = statements.map(\.sql)
        guard !sqls.isEmpty else { return 0 }
        let approval = try await QueryService.authorization(for: sqls, on: session, given: authorization)
        return try await TransactionScope.run(sqls, on: session, changesSchema: true, authorization: approval)
    }
}
