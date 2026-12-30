import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// What the Users tab reads, bound to one connection.
struct DatabaseUsersSource: Sendable {
    /// The connection and the database it reads. The accounts of one place
    /// say nothing about another.
    struct Place: Sendable, Equatable {
        var sessionID: UUID
        var database: String?
    }

    var place: Place
    var accounts: @Sendable () async throws -> AccountListing
    var access: @Sendable (AccountInfo, AccountListing) async throws -> AccountAccess
    var tableAccess: @Sendable (TableRef, AccountListing) async throws -> [TableAccess]
    /// Nil where the engine has no logins apart from its users.
    var logins: (@Sendable (AccountListing) -> LoginDatabasesSource)?
    /// Nil where the privileges of all accounts cannot be read in one go.
    var review: AccessReviewSource?
}

/// The accounts of a server and the access of the one, or to the table, that
/// is chosen. Access is read only for a choice: a server can have thousands
/// of accounts and of tables.
@MainActor
@Observable
final class DatabaseUsersModel {
    /// Which question the tab answers.
    enum Subject: Hashable { case accounts, tables, review }

    enum Reading<Value> {
        case none, running
        case read(Value)
        case failed(String)

        var value: Value? {
            if case .read(let value) = self { return value }
            return nil
        }
    }

    private(set) var listing: AccountListing? {
        didSet { accounts = Dictionary((listing?.accounts ?? []).map { ($0.name, $0) }) { first, _ in first } }
    }
    /// Those of `listing`: a review asks for each of its rows, and a server can
    /// have thousands of accounts.
    private var accounts: [AccountName: AccountInfo] = [:]
    private(set) var isLoading = false
    private(set) var loadError: String?
    private(set) var access: Reading<AccountAccess> = .none
    private(set) var tableAccess: Reading<[TableAccess]> = .none
    /// The databases of the chosen account when it is a login. They are read
    /// for the chosen one alone and after its access, since a server can have
    /// hundreds.
    private(set) var databases: LoginDatabasesModel?
    /// When the access that is shown was read.
    private(set) var readAt = Date.distantPast
    var subject = Subject.accounts
    var filter = ""
    /// Accounts the server made for itself are left out until asked for.
    var showsSystemAccounts = false
    let review = AccessReviewModel()
    private(set) var selection: AccountName?
    private(set) var table: TableRef?

    @ObservationIgnored private var source: DatabaseUsersSource?
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var reading: Task<Void, Never>?

    /// Reads the list, and again what is chosen. Another load that still
    /// runs is dropped. The model lives as long as its window, so nothing of
    /// the connection before may stay on the screen or be acted on.
    func load(from source: DatabaseUsersSource?) {
        let isSamePlace = self.source?.place == source?.place
        if !isSamePlace { forget() }
        // `USE` on MySQL leaves the server and all its accounts as they are.
        let isSameServer = source?.review?.isOfWholeServer == true && self.source?.place.sessionID == source?.place.sessionID
        review.use(source?.review, isSamePlace: isSamePlace || isSameServer)
        if source?.review == nil, subject == .review { subject = .accounts }
        self.source = source
        loading?.cancel()
        reading?.cancel()
        guard let source else {
            isLoading = false
            return
        }
        isLoading = true
        loading = Task { [weak self] in
            let result: Result<AccountListing, any Error>
            do { result = .success(try await source.accounts()) } catch { result = .failure(error) }
            guard let self, !Task.isCancelled else { return }
            self.isLoading = false
            switch result {
            case .success(let listing):
                self.listing = listing
                self.loadError = nil
                if let selection = self.selection, !listing.accounts.contains(where: { $0.name == selection }) {
                    self.selection = nil
                }
                self.readChoice()
            case .failure(let error):
                self.listing = nil
                self.loadError = UserAccessText.message(for: error)
            }
        }
    }

    private func forget() {
        listing = nil
        loadError = nil
        (access, tableAccess) = (.none, .none)
        databases = nil
        (selection, table) = (nil, nil)
        filter = ""
    }

    func waitForReads() async {
        await loading?.value
        await reading?.value
        await review.check.task?.value
    }

    func select(_ account: AccountName?) {
        guard selection != account else { return }
        selection = account
        access = .none
        databases = nil
        readChoice()
    }

    /// Whether the list has the account: one that a review names can be in a
    /// database that this tab does not list.
    func canOpen(_ account: AccountName) -> Bool { accounts[account] != nil }

    /// Chooses an account that another one's access names, and shows the list
    /// it is in.
    func open(_ account: AccountName) {
        guard let found = accounts[account] else { return }
        if found.isSystem { showsSystemAccounts = true }
        show(.accounts)
        filter = ""
        select(account)
    }

    /// The same for the account of a finding. The finding stays selected, for
    /// the way back.
    func open(_ risk: AccessRisk) {
        review.selection = .risk(risk.id)
        open(risk.account)
    }

    /// The account of a finding, if there is something to do about it here.
    /// What everybody has is no account's, and a role can only be dropped.
    func actionable(_ risk: AccessRisk) -> AccountInfo? {
        guard risk.holder != .everyone, let account = accounts[risk.account] else { return nil }
        return account.kind == .role && UserAccessText.dropRefusal(account, in: listing) != nil ? nil : account
    }

    func select(_ table: TableRef?) {
        guard self.table != table else { return }
        self.table = table
        tableAccess = .none
        readChoice()
    }

    func show(_ subject: Subject) {
        guard self.subject != subject else { return }
        self.subject = subject
        filter = ""
        readChoice()
    }

    var selectedAccount: AccountInfo? {
        listing?.accounts.first { $0.name == selection }
    }

    private func readChoice() {
        reading?.cancel()
        guard let source, let listing else { return }
        switch subject {
        case .accounts:
            guard let account = selectedAccount else {
                access = .none
                databases = nil
                return
            }
            if access.value == nil { access = .running }
            let ofLogin = LoginDatabasesModel.isLogin(account) ? logins(for: account.name) : nil
            databases = ofLogin
            reading = Task { [weak self] in
                let result = await Self.read { try await source.access(account, listing) }
                guard let self, !Task.isCancelled else { return }
                self.access = result
                self.readAt = Date()
                await ofLogin?.read()
            }
        case .tables:
            guard let table else { return }
            if tableAccess.value == nil { tableAccess = .running }
            reading = Task { [weak self] in
                let result = await Self.read { try await source.tableAccess(table, listing) }
                guard let self, !Task.isCancelled else { return }
                self.tableAccess = result
                self.readAt = Date()
            }
        case .review: review.readIfNeeded()
        }
    }

    /// What a sheet about `login` works with, or about one that is still to be
    /// made. Nil where the engine has no logins apart from its users.
    func logins(for login: AccountName?) -> LoginDatabasesModel? {
        guard let listing, let source = source?.logins?(listing) else { return nil }
        return LoginDatabasesModel(login: login, source: source)
    }

    /// The sheet that gives `user` another login, nil where it has one.
    func reconnection(of user: AccountInfo) -> UserReconnectModel? {
        guard user.kind == .databaseUser(orphaned: true), let listing, let source = source?.logins?(listing) else { return nil }
        return UserReconnectModel(user: user.name, accounts: listing.accounts, source: source)
    }

    private static func read<Value: Sendable>(_ body: () async throws -> Value) async -> Reading<Value> {
        do {
            return .read(try await body())
        } catch {
            return .failed(UserAccessText.message(for: error))
        }
    }

    // MARK: What the list shows

    /// The accounts to list, those of one database apart from those of the
    /// server, which only SQL Server has.
    var shownAccounts: (server: [AccountInfo], database: [AccountInfo]) {
        let shown = (listing?.accounts ?? []).filter { account in
            (showsSystemAccounts || !account.isSystem)
                && (filter.isEmpty || account.name.text.localizedStandardContains(filter))
        }
        return (shown.filter { $0.name.database == nil }, shown.filter { $0.name.database != nil })
    }

    /// Who reaches the chosen table, without the accounts the list hides.
    func shown(_ access: [TableAccess]) -> [TableAccess] {
        showsSystemAccounts ? access : access.filter { !$0.account.isSystem }
    }

    var hiddenSystemCount: Int {
        showsSystemAccounts ? 0 : (listing?.accounts ?? []).count(where: \.isSystem)
    }
}
