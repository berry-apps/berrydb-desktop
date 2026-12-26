import AppKit
import BerryCredentials
import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverTestKit
import BerryStore
import SwiftUI
import Synchronization
import Testing

@testable import BerryCore
@testable import BerryUI

/// The sheet for a new password: what it sends, what it saves and what it
/// keeps.
@MainActor
@Suite("Password change: the sheet", .serialized)
struct PasswordChangeModelTests {
    /// What the sheet did, seen from outside.
    private final class Record: Sendable {
        let sent = Mutex<[String]>([])
        let saved = Mutex<[UUID: String]>([:])
    }

    private let shop = PasswordChangeModel.SavedConnection(id: UUID(), name: "Shop")
    private let reports = PasswordChangeModel.SavedConnection(id: UUID(), name: "Reports")

    private func prepared(
        _ record: Record, outcome: PasswordChangeOutcome = .changed, isOwn: Bool = false, unsaved: Set<UUID> = []
    ) async -> PasswordChangeModel {
        let model = PasswordChangeModel(
            accountText: "app@10.%", isOwn: isOwn, savedConnections: [shop, reports], isMatchedByNameOnly: true,
            savePassword: { password, id in
                guard !unsaved.contains(id) else { return false }
                record.saved.withLock { $0[id] = password }
                return true
            }
        ) {
            PasswordChangeModel.Plan(
                preview: "ALTER USER `app`@`10.%` IDENTIFIED BY '********'",
                delivery: L("MySQL gets the password itself, so that it can check it against its password rules. It leaves passwords out of its logs unless it was started with --log-raw."),
                exposure: L("This connection is not encrypted. Others on the network can read the new password.")
            ) { password in
                record.sent.withLock { $0.append(password) }
                return outcome
            }
        }
        await model.prepare()
        return model
    }

    private func enter(_ password: String, into model: PasswordChangeModel) {
        model.password = password
        model.confirmation = password
    }

    @Test func nothingIsSentUntilBothFieldsAgree() async {
        let record = Record(), model = await prepared(record)
        #expect(!model.canApply)
        model.password = "hunter2"
        #expect(!model.canApply && !model.doesNotMatch)
        model.confirmation = "hunter"
        #expect(!model.canApply && model.doesNotMatch)
        await model.apply()
        #expect(record.sent.withLock { $0 } == [])
        model.confirmation = "hunter2"
        #expect(model.canApply)
    }

    /// No saved connection gets the password that was not chosen, and nothing
    /// typed stays behind.
    @Test func onlyChosenConnectionsGetThePassword() async {
        let record = Record(), model = await prepared(record)
        #expect(model.chosen.isEmpty)
        enter("hunter2", into: model)
        model.choose(reports, true)
        await model.apply()
        #expect(record.sent.withLock { $0 } == ["hunter2"])
        #expect(record.saved.withLock { $0 } == [reports.id: "hunter2"])
        #expect(model.isFinished && model.hasSent)
        #expect(model.password.isEmpty && model.confirmation.isEmpty)
    }

    /// The change is made then, so the sheet stays open to say what is left.
    @Test func aPasswordTheKeychainDidNotTakeIsSaid() async {
        let record = Record(), model = await prepared(record, unsaved: [shop.id])
        enter("hunter2", into: model)
        model.choose(shop, true)
        model.choose(reports, true)
        await model.apply()
        guard case .changed(let message) = model.phase else {
            Issue.record("The sheet does not say what is left to do")
            return
        }
        #expect(message.contains("Shop") && !message.contains("Reports") && !message.contains("hunter2"))
        #expect(!model.isFinished && model.plan == nil)
    }

    /// The sheet stays open with the server's words and what was typed.
    @Test func aRefusalKeepsTheSheetOpen() async {
        let record = Record(), model = await prepared(record, outcome: .refused("password is too short"))
        enter("hunter2", into: model)
        model.choose(shop, true)
        await model.apply()
        #expect(model.problem == "password is too short")
        #expect(model.canApply && !model.isFinished && !model.hasSent)
        #expect(record.saved.withLock { $0 }.isEmpty)
    }

    /// One send, nothing saved, and how to find out what happened.
    @Test func anUnknownOutcomeSavesNothingAndSendsNothingAgain() async throws {
        let record = Record(), model = await prepared(record, outcome: .unknown("connection reset"))
        enter("hunter2", into: model)
        model.choose(shop, true)
        await model.apply()
        let problem = try #require(model.problem)
        #expect(problem.contains("may or may not") && problem.contains("sign in with the new password") && problem.contains("connection reset"))
        #expect(record.sent.withLock { $0 }.count == 1)
        #expect(record.saved.withLock { $0 }.isEmpty)
        #expect(model.hasSent && !model.isFinished)
    }

    @Test func aDeclinedConfirmationSaysNothing() async {
        let record = Record(), model = await prepared(record, outcome: .declined)
        enter("hunter2", into: model)
        await model.apply()
        #expect(model.problem == nil && !model.isFinished && !model.hasSent && model.canApply)
    }

    // MARK: Generated and copied

    private func ownPasteboard() -> NSPasteboard { NSPasteboard(name: NSPasteboard.Name("berrydb-test-\(UUID().uuidString)")) }

    /// The account has a password nobody has seen, so it is not thrown away
    /// with the sheet.
    @Test func aGeneratedPasswordNobodyHasSeenStaysToBeCopied() async {
        let record = Record(), model = await prepared(record)
        model.generate()
        let made = model.password
        #expect(!model.holdsTheOnlyCopy)
        await model.apply()
        #expect(record.sent.withLock { $0 } == [made])
        guard case .changed(let message) = model.phase else {
            Issue.record("The sheet closes with the only copy of the password")
            return
        }
        #expect(!message.contains(made))
        #expect(!model.isFinished && model.holdsTheOnlyCopy && model.password == made)
        let pasteboard = ownPasteboard()
        defer { pasteboard.releaseGlobally() }
        model.copy(to: pasteboard)
        #expect(pasteboard.string(forType: .string) == made)
        #expect(!model.holdsTheOnlyCopy)
    }

    /// Copied, shown or stored in a saved connection before the change, it is
    /// known, and the sheet is done.
    @Test func aGeneratedPasswordThatIsKnownNeedsNoSheet() async {
        let pasteboard = ownPasteboard()
        defer { pasteboard.releaseGlobally() }
        let uses: [@MainActor (PasswordChangeModel) -> Void] = [
            { $0.copy(to: pasteboard) }, { $0.reveal(true) }, { [shop] in $0.choose(shop, true) },
        ]
        for use in uses {
            let model = await prepared(Record())
            model.generate()
            use(model)
            await model.apply()
            #expect(model.isFinished && model.password.isEmpty)
        }
        // Another one after that is as unknown as the first.
        let again = await prepared(Record())
        again.generate()
        again.copy(to: pasteboard)
        again.generate()
        await again.apply()
        #expect(!again.isFinished && again.holdsTheOnlyCopy)
    }

    @Test func aGeneratedPasswordTheKeychainDidNotTakeStays() async {
        let model = await prepared(Record(), unsaved: [shop.id])
        model.generate()
        model.choose(shop, true)
        await model.apply()
        guard case .changed(let message) = model.phase else {
            Issue.record("The sheet does not say what is left to do")
            return
        }
        #expect(message.contains("Shop") && model.holdsTheOnlyCopy)
    }

    /// Without an answer the account may have it.
    @Test func aGeneratedPasswordStaysWhenTheAnswerIsLost() async {
        let model = await prepared(Record(), outcome: .unknown("connection reset"))
        model.generate()
        await model.apply()
        #expect(model.problem != nil && model.holdsTheOnlyCopy && !model.isFinished)
        model.reveal(true)
        #expect(!model.holdsTheOnlyCopy && !model.password.isEmpty)
        // The next one is only in the field until it is sent.
        model.reveal(false)
        model.generate()
        #expect(!model.holdsTheOnlyCopy)
        // A refusal leaves the account as it was.
        let refused = await prepared(Record(), outcome: .refused("password is too short"))
        refused.generate()
        await refused.apply()
        #expect(!refused.holdsTheOnlyCopy)
    }

    /// Every policy that counts kinds of characters is met, and no two
    /// passwords are the same.
    @Test func aGeneratedPasswordHasEveryKindOfCharacter() {
        let made = (0..<200).map { _ in PasswordGenerator.make() }
        #expect(Set(made).count == made.count)
        let known = Set(PasswordGenerator.groups.flatMap { $0 })
        for password in made {
            #expect(password.count == 24)
            #expect(Set(password).isSubset(of: known))
            for group in PasswordGenerator.groups { #expect(!Set(password).isDisjoint(with: group)) }
        }
        #expect(known.isDisjoint(with: "0O1lI'\"\\`$%@ "))
    }

    @Test func aCopiedPasswordIsMarkedAsSecret() {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("berrydb-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        PasswordClipboard.copy("hunter2", to: pasteboard)
        #expect(pasteboard.string(forType: .string) == "hunter2")
        #expect(pasteboard.types?.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) == true)
    }

    // MARK: In the workspace

    private func profile(_ name: String, host: String = "db.example", username: String = "app", ssh: String? = nil) -> ConnectionProfile {
        var profile = ConnectionProfile(
            driverID: "postgres", name: name, host: host, port: 5432, username: username, database: "shop", sshEnabled: ssh != nil
        )
        profile.sshHost = ssh
        profile.sshUsername = "ops"
        return profile
    }

    /// Only connections that sign in to the same server with the account are
    /// named, and the change leaves them alone.
    @Test func savedConnectionsWithTheAccountAreNamed() async throws {
        let vm = try WorkspaceViewModel(storePath: NSTemporaryDirectory() + "berry-password-\(UUID().uuidString).sqlite")
        let record = Record()
        vm.savedPasswordWriter = { password, id in
            record.saved.withLock { $0[id] = password }
            return true
        }
        let same = profile("Same", host: "DB.example"), other = profile("Other server", host: "db2.example")
        let otherUser = profile("Other user", username: "admin"), tunnelled = profile("Behind a bastion", ssh: "bastion.example")
        for profile in [same, other, otherUser, tunnelled] { vm.save(profile: profile, secrets: ConnectionSecrets()) }

        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)])
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(
                driver: .postgres, name: "Users \(UUID().uuidString)", host: "db.example", username: "admin", password: "old", database: "shop"
            ),
            connection: connection, capabilities: Capabilities(transactions: true, userManagement: true), dialect: PostgresDialect(),
            driverDisplayName: "PostgreSQL", tunnel: nil, recordHistory: false
        )
        vm.session = session
        let side = RecordedConnection(matching: .contains, replies: UserAccessCatalog.postgres + [
            .rows("password_encryption", columns: ["encryption", "iterations"], rows: [[.text("scram-sha-256"), .text("2")]]),
        ])
        vm.accountConnections = UserAccessCatalog.connections(to: side, named: session.config.name)

        let scope = AccessScope(reader: AccountName("admin"), database: "shop", product: .postgres(version: 170_000))
        let app = AccountInfo(AccountName("app"))
        let listing = AccountListing(scope: scope, accounts: [app])
        let model = try #require(vm.passwordChange(of: app, in: listing, presenter: nil))
        #expect(model.savedConnections.map(\.name) == ["Same"])
        #expect(!model.isOwn && !model.isMatchedByNameOnly)

        await model.prepare()
        let plan = try #require(model.plan)
        #expect(plan.preview == #"ALTER ROLE "app" WITH PASSWORD '\#(SQLSecretRedactor.mask)'"#)
        // The server gets no password, so an open network is no danger to it.
        #expect(plan.exposure == nil)
        enter("hunter2", into: model)
        await model.apply()
        #expect(model.isFinished)
        #expect(record.saved.withLock { $0 }.isEmpty)
        #expect(session.config.password == "old")
        #expect(connection.statements.contains { $0.contains("SCRAM-SHA-256$2:") })
        #expect(!connection.statements.contains { $0.contains("hunter2") })
        #expect(!side.statements.contains { $0.hasPrefix("ALTER") })
    }

    /// A window that is signed in with the account signs in with the new
    /// password from then on, also when an administrator changed it.
    @Test func otherWindowsOfTheAccountGetThePassword() async throws {
        func window(_ driver: DriverID, _ username: String, host: String = "db.example") throws -> (WorkspaceViewModel, Session) {
            let vm = try WorkspaceViewModel(storePath: NSTemporaryDirectory() + "berry-password-\(UUID().uuidString).sqlite")
            let dialect: any SQLDialect = driver == .mysql ? MySQLDialect() : PostgresDialect()
            let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(driver == .mysql ? .mysql : .postgres)])
            let session = Session(
                id: UUID(), profileID: nil, isProduction: false,
                config: ConnectionConfig(
                    driver: driver, name: "Users \(UUID().uuidString)", host: host, username: username, password: "old", database: "shop"
                ),
                connection: connection, capabilities: Capabilities(transactions: true, userManagement: true), dialect: dialect,
                driverDisplayName: "Shop", tunnel: nil, recordHistory: false
            )
            vm.session = session
            return (vm, session)
        }
        let host = "db-\(UUID().uuidString.lowercased()).example"
        let (admin, adminSession) = try window(.postgres, "admin", host: host)
        let (same, sameSession) = try window(.postgres, "app", host: host)
        let (elsewhere, elsewhereSession) = try window(.postgres, "app")
        let side = RecordedConnection(matching: .contains, replies: UserAccessCatalog.postgres + [
            .rows("password_encryption", columns: ["encryption", "iterations"], rows: [[.text("scram-sha-256"), .text("2")]]),
        ])
        admin.accountConnections = UserAccessCatalog.connections(to: side, named: adminSession.config.name)
        let app = AccountInfo(AccountName("app"))
        let scope = AccessScope(reader: AccountName("admin"), database: "shop", product: .postgres(version: 170_000))
        let model = try #require(admin.passwordChange(of: app, in: AccountListing(scope: scope, accounts: [app]), presenter: nil))
        #expect(!model.leavesOpenWindows)
        await model.prepare()
        enter("hunter2", into: model)
        await model.apply()
        #expect(model.isFinished)
        #expect(sameSession.config.password == "hunter2")
        #expect(adminSession.config.password == "old" && elsewhereSession.config.password == "old")

        // A user kept in a database can have the name of the login, and the
        // window may be signed in as that one.
        let contained = AccountInfo(AccountName("app", database: "shop"))
        let shared = AccountListing(scope: scope, accounts: [app, contained])
        let login = try #require(admin.passwordChange(of: app, in: shared, presenter: nil))
        #expect(login.leavesOpenWindows)
        await login.prepare()
        enter("hunter3", into: login)
        await login.apply()
        #expect(login.isFinished)
        #expect(sameSession.config.password == "hunter2")
        // A user without a password signs in nowhere.
        let orphan = AccountInfo(contained.name, kind: .databaseUser(orphaned: true), canSignIn: false)
        let beside = AccountListing(scope: scope, accounts: [app, orphan])
        #expect(try #require(admin.passwordChange(of: app, in: beside, presenter: nil)).leavesOpenWindows == false)

        // On MySQL the name does not tell which account it is.
        let (root, _) = try window(.mysql, "root", host: host)
        let (named, _) = try window(.mysql, "app", host: host)
        let account = AccountInfo(AccountName("app", host: "10.%"))
        let onMySQL = AccessScope(reader: AccountName("root", host: "%"), product: .mysql(matchesWildcards: true))
        let unsure = try #require(root.passwordChange(of: account, in: AccountListing(scope: onMySQL, accounts: [account]), presenter: nil))
        #expect(unsure.leavesOpenWindows)
        withExtendedLifetime([same, elsewhere, named]) {}
    }

    /// The network is named where the password itself goes over it.
    @Test func anOpenNetworkIsSaid() {
        func exposure(_ mode: TLSMode, host: String = "db.example") -> String? {
            PasswordText.exposure(ConnectionConfig(driver: .mysql, name: "Shop", host: host, tlsMode: mode))
        }
        #expect(exposure(.disable)?.contains("not encrypted") == true)
        #expect(exposure(.prefer)?.contains("only if the server offers it") == true)
        #expect(exposure(.require) == nil)
        #expect(exposure(.disable, host: "127.0.0.1") == nil)
    }

    // MARK: Pictures

    @Test(.enabled(if: ViewSnapshot.folder != nil))
    func pictures() async throws {
        let ready = await prepared(Record(), isOwn: true)
        ready.password = "hunter2"
        ready.confirmation = "hunter"
        let size = CGSize(width: 480, height: 620)
        try await ViewSnapshot.write("password-change", size: size, PasswordChangeSheet(session: nil, model: ready, onClose: {}))
        let refused = await prepared(Record(), outcome: .unknown("connection reset by peer"))
        enter("hunter2", into: refused)
        await refused.apply()
        try await ViewSnapshot.write("password-change-unknown", size: size, PasswordChangeSheet(session: nil, model: refused, onClose: {}))
        let unsaved = await prepared(Record(), unsaved: [shop.id])
        enter("hunter2", into: unsaved)
        unsaved.choose(shop, true)
        await unsaved.apply()
        try await ViewSnapshot.write(
            "password-change-not-stored", size: CGSize(width: 480, height: 260), looks: [.light],
            PasswordChangeSheet(session: nil, model: unsaved, onClose: {})
        )
        let generated = await prepared(Record())
        generated.generate()
        await generated.apply()
        try await ViewSnapshot.write(
            "password-change-generated", size: CGSize(width: 480, height: 260), PasswordChangeSheet(session: nil, model: generated, onClose: {})
        )
    }
}
