import BerryCore
import BerryCredentials
import BerryDataSourceKit
import BerryDriverKit
import BerryStore
import Foundation

/// The account a connection signs in with, as far as its settings say.
struct SignInAccount: Equatable, Sendable {
    private var driver: DriverID
    private var host: String
    private var port: Int?
    /// Two servers behind two bastions can have the same private address.
    private var bastion: String?
    var username: String
    /// Where the account is kept, for the engines that keep accounts in a
    /// database.
    var database: String?

    init(_ config: ConnectionConfig) {
        driver = config.driver
        host = (config.host ?? "").lowercased()
        port = config.port ?? Self.defaultPorts[config.driver]
        bastion = config.ssh.map { "\($0.host.lowercased()):\($0.port)" }
        username = config.username ?? ""
        if config.driver == .mongodb {
            let named: [String?] = [config.mongoAuthDatabase, config.database]
            database = named.compactMap { $0 }.first { !$0.isEmpty } ?? "admin"
        }
    }

    private static let defaultPorts: [DriverID: Int] = [.postgres: 5432, .mysql: 3306, .sqlserver: 1433, .mongodb: 27017]
}

extension WorkspaceViewModel {
    /// The sheet for a new password of `account`, nil without a connection.
    func passwordChange(
        of account: AccountInfo, in listing: AccountListing, presenter: (any WritePrompter)? = QueryService.writePrompter
    ) -> PasswordChangeModel? {
        guard let session, session.dialect is any PasswordChanging else { return nil }
        let directory = AccountDirectory(connections: accountConnections)
        let isOwn = listing.scope.signIn == account.name
        var wanted = SignInAccount(session.config)
        let own = wanted
        wanted.username = account.name.name
        let exposure = PasswordText.exposure(session.config)
        // Which account MySQL takes for a user name depends on the address,
        // so another window with the name may use another account. On SQL
        // Server a user with a password in a database can have the name of a
        // login (https://learn.microsoft.com/en-us/sql/relational-databases/security/contained-database-users-making-your-database-portable).
        let isNameShared = account.name.database == nil && listing.accounts.contains { other in
            other.kind == .password && other.name.database != nil && other.name.name == account.name.name
        }
        let isCertain = !isNameShared && (isOwn || session.config.driver != .mysql)
        let signedIn = isOwn ? own : wanted
        let others = Self.windows(signedInAs: signedIn, in: account.name.database).filter { $0 !== self }
        return PasswordChangeModel(
            accountText: account.name.text, isOwn: isOwn,
            savedConnections: savedConnections(of: wanted, includingOpen: isOwn),
            isMatchedByNameOnly: session.config.driver == .mysql, leavesOpenWindows: !isCertain && !others.isEmpty,
            savePassword: savedPasswordWriter
        ) {
            guard let change = try await directory.passwordChange(of: account, in: listing, on: session) else {
                throw DriverError.unsupported(UserAccessText.passwordRefusal(account) ?? L("The password of this account cannot be changed here."))
            }
            return PasswordChangeModel.Plan(
                preview: change.preview, delivery: PasswordText.delivery(change),
                exposure: change.method.value == .plain ? exposure : nil
            ) { password in
                let outcome = await PasswordText.outcome { try await change.apply(password, on: session, presenter: presenter) }
                if outcome == .changed, isCertain {
                    await WorkspaceViewModel.useInOpenWindows(password, for: signedIn, in: account.name.database)
                }
                return outcome
            }
        }
    }

    /// The windows of the app that are signed in with an account. `database`
    /// is where SQL Server keeps one without a login.
    private static func windows(signedInAs account: SignInAccount, in database: String?) -> [WorkspaceViewModel] {
        openWorkspaces.allObjects.filter { workspace in
            guard let config = workspace.session?.config, SignInAccount(config) == account else { return false }
            return database == nil || config.database == database
        }
    }

    /// They open side connections of their own, and the server can lock an
    /// account after some sign-ins with an old password.
    private static func useInOpenWindows(_ password: String, for account: SignInAccount, in database: String?) {
        for workspace in windows(signedInAs: account, in: database) { workspace.session?.config.changePassword(to: password) }
    }

    /// The same for the windows of MongoDB, whose settings are those of the
    /// saved connection.
    private static func useInOpenWindows(_ password: String, for account: SignInAccount, keptIn scope: DataSourceAccountScope?) {
        for workspace in openWorkspaces.allObjects {
            guard let connection = workspace.dataSourceSession?.connection, connection.accountScope == scope,
                  connection.signsIn(as: account.username), let config = workspace.openProfile?.makeConfig(password: nil),
                  SignInAccount(config) == account
            else { continue }
            connection.useFromNowOn(password: password)
        }
    }

    /// The same for a user of MongoDB.
    func dataSourcePasswordChange(
        of username: String, presenter: (any WritePrompter)? = QueryService.writePrompter
    ) -> PasswordChangeModel? {
        guard let session = dataSourceSession else { return nil }
        let isOwn = session.connection.signsIn(as: username)
        let config = openProfile?.makeConfig(password: nil)
        var wanted = config.map(SignInAccount.init)
        wanted?.username = username
        let account = wanted, scope = session.connection.accountScope
        let exposure = config.flatMap(PasswordText.exposure)
        return PasswordChangeModel(
            accountText: username, isOwn: isOwn,
            savedConnections: wanted.map { savedConnections(of: $0, includingOpen: isOwn) } ?? [],
            savePassword: savedPasswordWriter
        ) {
            PasswordChangeModel.Plan(
                preview: DataSourceUserCommandPreview.renderPasswordChange(
                    username: username, scope: session.connection.accountScope
                ),
                delivery: L("MongoDB receives the password itself and calculates what it stores."), exposure: exposure
            ) { password in
                let outcome = await DataSourceWriteGate.applyPasswordChange(
                    of: username, to: password, on: session, presenter: presenter
                )
                if outcome == .changed, let account {
                    await WorkspaceViewModel.useInOpenWindows(password, for: account, keptIn: scope)
                }
                return outcome
            }
        }
    }

    /// The saved connections that sign in as `account`, the open one first.
    private func savedConnections(
        of account: SignInAccount, includingOpen: Bool
    ) -> [PasswordChangeModel.SavedConnection] {
        let found = profiles.filter { profile in
            if includingOpen, profile.id == activeProfileID { return true }
            return SignInAccount(profile.makeConfig(password: nil)) == account
        }
        let open = found.filter { $0.id == activeProfileID }, others = found.filter { $0.id != activeProfileID }
        return (open + others).map { PasswordChangeModel.SavedConnection(id: $0.id, name: $0.name) }
    }
}

/// What the password sheet says about the server.
enum PasswordText {
    static func delivery(_ change: PasswordChange) -> String {
        switch (change.method.value, change.scope.product) {
        case (.scramSHA256, _):
            L("The server gets a SCRAM-SHA-256 value that is calculated on this Mac, not the password. So the password cannot end up in its log or its statistics, and it cannot check it against password rules.")
        case (.md5, _):
            L("The server is set to store MD5 values. It gets one that is calculated on this Mac, not the password. MD5 is weak: consider setting password_encryption to scram-sha-256.")
        case (.nativeHash, _):
            L("The server gets a hash that is calculated on this Mac, not the password. If its general log is on, the hash is written there.")
        case (.plain, .mariadb):
            L("MariaDB gets the password itself, because it checks passwords or because the account's authentication plugin needs it. If its general or slow query log is on, the password is written there as plain text.")
        case (.plain, .sqlServer), (.plain, .azureSQLDatabase):
            L("SQL Server gets the password itself, so that it can check it against its password policy. An audit or a trace on the server can record the statement.")
        case (.plain, _):
            L("MySQL gets the password itself, so that it can check it against its password rules. It leaves passwords out of its logs unless it was started with --log-raw.")
        }
    }

    /// Whether the way to the server hides what is sent. A tunnel does up to
    /// its far end.
    static func exposure(_ config: ConnectionConfig) -> String? {
        guard config.ssh == nil, !["localhost", "127.0.0.1", "::1"].contains(config.host ?? "") else { return nil }
        return switch config.tlsMode {
        case .disable: L("This connection is not encrypted. Others on the network can read the new password.")
        case .prefer: L("This connection is encrypted only if the server offers it. Without encryption others on the network can read the new password.")
        case .require, .verifyCA, .verifyFull: nil
        }
    }

    static func outcome(of change: () async throws -> Bool) async -> PasswordChangeOutcome {
        do {
            return try await change() ? .changed : .declined
        } catch let unknown as PasswordChange.OutcomeUnknown {
            return .unknown(unknown.reason)
        } catch {
            return .refused(writeFailureMessage(error))
        }
    }
}
