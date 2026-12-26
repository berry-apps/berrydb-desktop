import BerryDriverKit

/// The user a login is to have in one database.
public struct DatabaseUserDesign: Sendable, Equatable {
    public var database: String
    /// The one it has already.
    public var user: DatabaseUser?
    public var roles: Set<String>

    public init(database: String, user: DatabaseUser? = nil, roles: Set<String> = []) {
        self.database = database
        self.user = user
        self.roles = roles
    }
}

/// Statements about one login in several databases. Each database has a
/// transaction of its own: one that is read-only or whose user cannot be made
/// does not take the login and the other databases down with it.
public struct LoginPlan: Sendable, Equatable {
    public enum Subject: Sendable, Hashable {
        /// The account that signs in.
        case account
        case database(String)
    }

    struct Step: Sendable, Equatable {
        let subject: Subject
        let statements: [DesignStatement]

        init(_ subject: Subject, _ sql: [String]) {
            self.subject = subject
            statements = sql.map(DesignStatement.init(sql:))
        }
    }

    let steps: [Step]
    let highPrivileges: [String]

    init(_ steps: [Step], highPrivileges: [String] = []) {
        self.steps = steps.filter { !$0.statements.isEmpty }
        self.highPrivileges = highPrivileges
    }

    public var isEmpty: Bool { steps.isEmpty }
    public var subjects: [Subject] { steps.map(\.subject) }
    /// As a screen may show them, passwords masked.
    public var statements: [String] { steps.flatMap(\.statements).map(\.display) }

    /// `message`, an error the server gave for one of the statements, without
    /// their passwords.
    public func masking(_ message: String) -> String {
        SQLSecretRedactor.redact(message: message, of: steps.flatMap(\.statements).map(\.sql), driver: nil)
    }

    // MARK: What can be planned

    /// Opens databases to a login that exists, or changes its roles there.
    public static func opening(_ designs: [DatabaseUserDesign], for login: AccountName, dialect: any LoginMapping) -> LoginPlan {
        LoginPlan(designs.map { design in
            let sql = dialect.statements(opening: design.database, for: login, user: design.user, roles: design.roles)
            return Step(.database(design.database), sql)
        })
    }

    /// Drops the login, then `users`. In this order nothing is lost when the
    /// server refuses to drop the login, as it does while somebody is signed
    /// in with it. A user can be dropped after its login.
    public static func dropping(_ login: AccountInfo, users: [DatabaseUser], dialect: any LoginMapping) -> LoginPlan? {
        guard let drop = dialect.dropStatement(for: login) else { return nil }
        let steps = users.filter { !$0.isOwner }.map { Step(.database($0.database), [dialect.dropStatement(for: $0)]) }
        return LoginPlan([Step(.account, [drop])] + steps)
    }

    public static func reconnecting(_ user: AccountName, to login: AccountName, dialect: any LoginMapping) -> LoginPlan? {
        guard let database = user.database, let sql = dialect.reconnectStatement(for: user, to: login) else { return nil }
        return LoginPlan([Step(.database(database), [sql])])
    }

    // MARK: Running it

    public struct Failure: Sendable {
        public let database: String
        public let error: any Error
        /// No answer came, so it can have been done all the same.
        public let mayBeDone: Bool

        public init(database: String, error: any Error, mayBeDone: Bool = false) {
            self.database = database
            self.error = error
            self.mayBeDone = mayBeDone
        }
    }

    public struct Outcome: Sendable {
        public var done: [Subject]
        public var failures: [Failure]
        /// The databases whose statements were not sent, because the
        /// connection was lost before.
        public var notSent: [String]

        public var isComplete: Bool { failures.isEmpty && notSent.isEmpty }

        public init(done: [Subject] = [], failures: [Failure] = [], notSent: [String] = []) {
            self.done = done
            self.failures = failures
            self.notSent = notSent
        }
    }

    /// No answer came about the account itself, so the server may have made
    /// or dropped it. The databases were not asked.
    public struct Unanswered: Error {
        public let error: any Error

        public init(error: any Error) { self.error = error }
    }

    /// Asks once for everything and runs step after step. Returns nil when
    /// that was declined. Throws when the account itself was refused, which
    /// is first, so nothing else was sent, and `Unanswered` when that is not
    /// known. What a database refused is in the outcome.
    public func apply(
        on session: Session, presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async throws -> Outcome? {
        let all = steps.flatMap(\.statements).map(\.sql)
        guard !all.isEmpty else { return Outcome() }
        try await TransactionScope.checkAccountChange(on: session)
        guard let authorization = await QueryService.authorizeAccountCreation(
            all, highPrivileges: highPrivileges, on: session, presenter: presenter
        ) else { return nil }
        defer { authorization.finish() }
        var outcome = Outcome()
        var isLost = false
        for step in steps {
            guard case .database(let database) = step.subject else {
                do {
                    try await TransactionScope.runAccountChange(step.statements.map(\.sql), on: session, authorization: authorization)
                } catch let error where session.mayHaveApplied(error) {
                    throw Unanswered(error: error)
                }
                outcome.done.append(step.subject)
                continue
            }
            if isLost {
                outcome.notSent.append(database)
                continue
            }
            do {
                try await TransactionScope.runAccountChange(step.statements.map(\.sql), on: session, authorization: authorization)
                outcome.done.append(step.subject)
            } catch {
                isLost = session.mayHaveApplied(error)
                outcome.failures.append(Failure(database: database, error: error, mayBeDone: isLost))
            }
        }
        return outcome
    }
}

extension UserDesign {
    /// How the account is made on an engine with logins, and its users in
    /// `databases` with it. Empty while the dialect refuses the design.
    public func loginPlan(opening databases: [DatabaseUserDesign], dialect: any LoginMapping, scope: AccessScope) -> LoginPlan {
        guard rejection(dialect: dialect) == nil else { return LoginPlan([]) }
        guard !dialect.makesUsersWithoutLogin(scope) else {
            let roles = databases.first { $0.database == scope.database }?.roles ?? []
            return LoginPlan([LoginPlan.Step(.account, dialect.statements(creatingUser: username, password: password, roles: roles))])
        }
        let account = LoginPlan.Step(.account, statements(dialect: dialect).map(\.sql))
        guard !account.statements.isEmpty else { return LoginPlan([]) }
        let users = LoginPlan.opening(databases, for: AccountName(username), dialect: dialect)
        return LoginPlan([account] + users.steps, highPrivileges: highPrivileges(in: dialect.grantOptions()))
    }
}

extension AccountDirectory {
    public func databases(of login: AccountName?, in listing: AccountListing, on session: Session) async throws -> [LoginDatabase] {
        try await readingLogins(session) { try await $0.databases(of: login, $1, scope: listing.scope) }
    }

    /// Asked for one database at a time, so that a list of hundreds fills in
    /// as they are read, and another choice stops it.
    public func content(
        of database: String, for login: AccountName?, in listing: AccountListing, on session: Session
    ) async throws -> LoginDatabaseContent {
        try await readingLogins(session) { try await $0.content(of: database, for: login, $1, scope: listing.scope) }
    }

    private func readingLogins<Value: Sendable>(
        _ session: Session, _ body: @escaping @Sendable (any LoginMapping, any ActivityQuerying) async throws -> Value
    ) async throws -> Value {
        try await reading(session) { dialect, server in
            guard let logins = dialect as? any LoginMapping else {
                throw DriverError.unsupported("This engine has no logins apart from its users.")
            }
            return try await body(logins, server)
        }
    }
}
