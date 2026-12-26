import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// What the screens about a login read and send, bound to one connection.
struct LoginDatabasesSource: Sendable {
    let dialect: any LoginMapping
    let scope: AccessScope
    let databases: @Sendable (AccountName?) async throws -> [LoginDatabase]
    let content: @Sendable (String, AccountName?) async throws -> LoginDatabaseContent
    /// Asks for approval and returns nil when that was declined.
    let send: @Sendable (LoginPlan) async throws -> LoginPlan.Outcome?
}

/// The databases of a server as one login meets them, read one after another,
/// and what is chosen for them.
@MainActor
@Observable
final class LoginDatabasesModel: Identifiable {
    struct Row: Identifiable {
        let database: LoginDatabase
        var content: DatabaseUsersModel.Reading<LoginDatabaseContent> = .none
        /// The roles the login is to have there, nil while nothing was
        /// chosen.
        var choice: Set<String>?

        var id: String { database.name }
        var user: DatabaseUser? { content.value?.user }
        /// Chosen or as they are, nil where the login has no user.
        var roles: Set<String>? { choice ?? user.map { Set($0.roles) } }
        var canChange: Bool { database.obstacle == nil && !database.isOwned && user?.isOwner != true }
        var isChanged: Bool {
            guard canChange, let choice else { return false }
            guard let user else { return true }
            return Set(user.roles) != choice
        }
    }

    /// Nil while the login is still to be made.
    private(set) var login: AccountName?
    private(set) var rows: [Row] = []
    /// True until the first reading is over, since nothing is known before.
    private(set) var isReading = true
    private(set) var loadError: String?
    private(set) var isApplying = false
    /// What came of the statements that were sent last.
    private(set) var report: [AccessChangeText.Line] = []
    /// Statements were sent, so what is shown elsewhere can be out of date.
    private(set) var hasSent = false
    /// Something that was asked for is missing and can be sent again.
    private(set) var isIncomplete = false
    private(set) var isDropped = false
    var dropsUsers = false

    @ObservationIgnored private let source: LoginDatabasesSource

    init(login: AccountName?, source: LoginDatabasesSource) {
        self.login = login
        self.source = source
    }

    /// Whether `account` opens the door to the server and has its users in
    /// databases.
    nonisolated static func isLogin(_ account: AccountInfo) -> Bool {
        account.name.database == nil && account.kind != .role
    }

    /// The account is made in the database of the connection, and in no other.
    var makesUsersWithoutLogin: Bool { source.dialect.makesUsersWithoutLogin(source.scope) }

    // MARK: Reading

    /// Lists the databases and asks each for the user of the login. For a new
    /// login only the roles would come back, so they wait until its database
    /// is chosen. The caller's task ends the reading when it is cancelled.
    func read() async {
        isReading = true
        defer { isReading = false }
        let found: [LoginDatabase]
        do {
            found = try await source.databases(login)
        } catch {
            if !Task.isCancelled { loadError = UserAccessText.message(for: error) }
            return
        }
        guard !Task.isCancelled else { return }
        loadError = nil
        let chosen = rows.reduce(into: [String: Set<String>]()) { $0[$1.id] = $1.choice }
        let isInPlace = makesUsersWithoutLogin
        rows = found.map { Row(database: $0, choice: chosen[$0.name] ?? (isInPlace ? [] : nil)) }
        guard login != nil || isInPlace else { return }
        for database in found where database.obstacle == nil {
            await readContent(of: database.name)
            guard !Task.isCancelled else { return }
        }
    }

    func readContent(of name: String) async {
        change(name) { if $0.content.value == nil { $0.content = .running } }
        let content: DatabaseUsersModel.Reading<LoginDatabaseContent>
        do {
            content = .read(try await source.content(name, login))
        } catch {
            content = .failed(UserAccessText.message(for: error))
        }
        guard !Task.isCancelled else { return }
        change(name) { $0.content = content }
    }

    /// How many of the databases that can be read have answered.
    var progress: (read: Int, total: Int) {
        let open = rows.filter { $0.database.obstacle == nil }
        let waiting = open.filter { row in
            switch row.content {
            case .none, .running: true
            case .read, .failed: false
            }
        }
        return (open.count - waiting.count, open.count)
    }

    /// Where the login is known to come in, as a user or as the owner.
    var opened: [Row] { rows.filter { $0.user != nil || $0.database.isOwned } }

    /// Where nobody can say whether it has a user.
    var unchecked: [Row] { rows.filter { LoginText.unchecked($0) != nil } }

    // MARK: Choosing

    /// The server's own databases are left out, but not a user in one.
    var choosable: [Row] { rows.filter { !$0.database.isSystem || $0.user != nil || makesUsersWithoutLogin } }

    /// A user that is there is not taken away here.
    func canOpen(_ row: Row) -> Bool {
        row.canChange && row.user == nil && (login == nil || row.content.value != nil)
    }

    func setOpen(_ name: String, _ isOpen: Bool) {
        change(name) { $0.choice = isOpen ? $0.choice ?? [] : nil }
    }

    func setRole(_ role: String, _ isIn: Bool, in name: String) {
        change(name) { row in
            var roles = row.roles ?? []
            if isIn { roles.insert(role) } else { roles.remove(role) }
            row.choice = roles
        }
    }

    private func change(_ name: String, _ body: (inout Row) -> Void) {
        guard let index = rows.firstIndex(where: { $0.id == name }) else { return }
        body(&rows[index])
    }

    private var designs: [DatabaseUserDesign] {
        rows.filter(\.isChanged).map { DatabaseUserDesign(database: $0.id, user: $0.user, roles: $0.roles ?? []) }
    }

    /// The statements for a login that is there, nil for one that is not.
    var plan: LoginPlan? {
        login.map { LoginPlan.opening(designs, for: $0, dialect: source.dialect) }
    }

    func plan(for design: UserDesign) -> LoginPlan {
        design.loginPlan(opening: designs, dialect: source.dialect, scope: source.scope)
    }

    var canApply: Bool { !isApplying && plan?.isEmpty == false }

    /// The person is signed in with this login.
    var isOwn: Bool { login == source.scope.reader }

    /// A role is taken from the login the person is signed in with.
    var takesFromReader: Bool {
        isOwn && rows.contains { row in
            guard row.isChanged, let user = row.user else { return false }
            return !Set(user.roles).isSubset(of: row.roles ?? [])
        }
    }

    // MARK: Sending

    /// Makes the account with its users and returns whether all of it was
    /// done. When a database refused its user, the login is there from then
    /// on, and `apply` sends the part that is missing.
    func create(_ design: UserDesign) async -> Bool {
        guard let outcome = await send(plan(for: design)) else { return false }
        let name = AccountName(design.username)
        login = name
        report = LoginText.created(name, outcome)
        isIncomplete = !outcome.isComplete
        return outcome.isComplete
    }

    /// Changes the databases of a login that is there and asks each again.
    func apply() async {
        guard let plan, let outcome = await send(plan) else { return }
        report = LoginText.changed(outcome)
        isIncomplete = !outcome.isComplete
        for case .database(let name) in plan.subjects { await readContent(of: name) }
    }

    /// The users that stay behind without a login when it is dropped.
    var leftBehind: [DatabaseUser] { rows.compactMap(\.user).filter { !$0.isOwner } }

    /// The server does not drop a login that owns a database
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/drop-login-transact-sql).
    var owned: [String] { rows.filter(\.database.isOwned).map(\.id) }

    func dropPlan(of account: AccountInfo) -> LoginPlan? {
        LoginPlan.dropping(account, users: dropsUsers ? leftBehind : [], dialect: source.dialect)
    }

    /// Returns whether everything was dropped that was to be.
    func drop(_ account: AccountInfo) async -> Bool {
        guard let plan = dropPlan(of: account), let outcome = await send(plan) else { return false }
        isDropped = true
        report = LoginText.dropped(account.name, outcome)
        return outcome.isComplete
    }

    /// Nil when it was declined, or when the account was refused, which is
    /// then in the report.
    private func send(_ plan: LoginPlan) async -> LoginPlan.Outcome? {
        guard !isApplying, !plan.isEmpty else { return nil }
        isApplying = true
        defer { isApplying = false }
        report = []
        do {
            guard let outcome = try await source.send(plan) else { return nil }
            hasSent = true
            // Chosen no longer, but there.
            for case .database(let name) in outcome.done { change(name) { $0.choice = nil } }
            return outcome
        } catch let unanswered as LoginPlan.Unanswered {
            hasSent = true
            report = [LoginText.unanswered(plan.masking(writeFailureMessage(unanswered.error)))]
            return nil
        } catch {
            hasSent = true
            report = [AccessChangeText.Line(plan.masking(writeFailureMessage(error, namingTheRest: true)), .stop)]
            return nil
        }
    }
}
