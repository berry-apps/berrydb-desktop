import BerryDriverKit
import Foundation

/// Declarative new-user definition for the user designer
/// Mirrors `TableDesign`'s shape: the
/// form edits this model, the dialect renders DDL, the SQL preview is ALWAYS
/// shown before applying, and apply runs through the single QueryService
/// path.
///
/// Scope: create only, since password rotation and per-grant revoke are
/// separate per-row actions in the user list, and only the grants of
/// `SQLDialect.grantOptions()`: privileges on a database, or server roles.
public struct UserGrantDesign: Sendable, Equatable, Identifiable {
    public var id = UUID()
    /// The `id` of one of the dialect's grant options, empty until one is
    /// chosen.
    public var privilege: String
    /// Empty for a server role, which names no database.
    public var database: String

    public init(id: UUID = UUID(), privilege: String = "", database: String = "") {
        self.id = id
        self.privilege = privilege
        self.database = database
    }

    /// Whether this grant names a database. Before a privilege is chosen the
    /// engine's first option answers, so the field does not appear and then
    /// vanish on an engine that grants only server roles.
    public func takesDatabase(in options: [GrantOption]) -> Bool {
        (option(in: options) ?? options.first)?.scope == .database
    }

    /// The option chosen, nil when none is or `options` does not hold it.
    func option(in options: [GrantOption]) -> GrantOption? {
        options.first { $0.id == privilege }
    }

    /// The option chosen once the grant has everything its statement needs.
    func completeOption(in options: [GrantOption]) -> GrantOption? {
        guard let option = option(in: options) else { return nil }
        let namesDatabase = !database.trimmingCharacters(in: .whitespaces).isEmpty
        return option.scope == .database && !namesDatabase ? nil : option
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

    /// Whether the design is complete and grants only what `grantOptions`,
    /// the engine's own list, holds.
    public func isValid(grantOptions: [GrantOption]) -> Bool {
        !username.trimmingCharacters(in: .whitespaces).isEmpty
            && !password.isEmpty
            && grants.allSatisfy { $0.completeOption(in: grantOptions) != nil }
    }

    /// The chosen grants that give control over the server, each once, in
    /// the order they were added.
    public func highPrivileges(in options: [GrantOption]) -> [String] {
        var names: [String] = []
        for grant in grants {
            guard let option = grant.option(in: options), option.isHighPrivilege, !names.contains(option.id) else { continue }
            names.append(option.id)
        }
        return names
    }

    /// Why `dialect` cannot create this user as designed, or nil when it can.
    public func rejection(dialect: any SQLDialect) -> String? {
        dialect.passwordRejection(password) ?? unlistedPrivilege(dialect: dialect).map {
            "This engine does not offer \($0) as a grant. Choose one from the list."
        }
    }

    /// A chosen privilege the engine's list does not hold, such as one
    /// chosen before the window switched to another connection.
    private func unlistedPrivilege(dialect: any SQLDialect) -> String? {
        let options = dialect.grantOptions()
        return grants.first { !$0.privilege.isEmpty && $0.option(in: options) == nil }?.privilege
    }

    /// Empty when the dialect builds no `CREATE USER`, the grants included:
    /// a GRANT for an account that was never created fails, or on MariaDB
    /// without `NO_AUTO_CREATE_USER` in its `sql_mode` creates the account
    /// with no password (https://mariadb.com/kb/en/sql-mode/). Empty too when
    /// a grant is not one the engine offers, whose text must not reach a
    /// statement. A grant still being filled in is left out; `isValid` is
    /// false until it is complete.
    public func statements(dialect: any SQLDialect) -> [DesignStatement] {
        let effectiveHost = host.trimmingCharacters(in: .whitespaces).isEmpty ? nil : host
        guard let create = dialect.createUserSQL(username: username, password: password, host: effectiveHost) else {
            return []
        }
        guard unlistedPrivilege(dialect: dialect) == nil else { return [] }
        let options = dialect.grantOptions()
        var result = [create]
        for grant in grants {
            if let sql = grant.completeOption(in: options)?.sql(
                on: grant.database, to: username, host: effectiveHost, dialect: dialect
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
    /// request that names the high privileges among the grants, in a
    /// transaction as `TableDesign.apply` does. MySQL commits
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
        on session: Session, previewed: [DesignStatement]? = nil, authorization: WriteAuthorization? = nil,
        presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async throws -> Int {
        let dialect = await Self.dialect(for: session)
        // An empty run returns 0, which a caller reports as success, so a
        // refused design throws instead.
        if let reason = rejection(dialect: dialect) { throw DriverError.unsupported(reason) }
        guard isValid(grantOptions: dialect.grantOptions()) else {
            throw DriverError.unsupported("Enter a username and a password, and complete every grant.")
        }
        let statements = statements(dialect: dialect)
        if let previewed, previewed != statements {
            throw DriverError.unsupported(
                "The session's settings changed after the statements were shown. Review them again."
            )
        }
        let sqls = statements.map(\.sql)
        guard !sqls.isEmpty else { return 0 }
        var approval = authorization
        if approval == nil {
            approval = await QueryService.authorizeAccountCreation(
                sqls, highPrivileges: highPrivileges(in: dialect.grantOptions()), on: session, presenter: presenter
            )
        }
        guard let approval else { throw DriverError.cancelled }
        return try await TransactionScope.run(sqls, on: session, changesSchema: true, authorization: approval)
    }
}
