import BerryDriverKit
import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import BerryCore
@testable import BerryCredentials
@testable import BerryStore
@testable import BerryUI

/// What the app does with a connection whose stored row it did not write.
/// The key and the secrets are in memory, and nothing reaches a server: each
/// connect here ends with the question or is only checked.
@MainActor
@Suite("Sealed connections", .serialized)
struct ConnectionSealFlowTests {
    /// Stands in for the Keychain item with the key.
    final class KeyBox: @unchecked Sendable {
        var data: Data?
        var isLocked = false
        var refusesWrites = false
        /// How many reads find nothing before `data` is there.
        var emptyReads = 0

        var store: MCPAccessKeyStore {
            MCPAccessKeyStore(
                read: {
                    if self.isLocked { throw MCPAccessKeyStore.KeyError.keychainReadFailed(-25308) }
                    guard self.emptyReads == 0 else {
                        self.emptyReads -= 1
                        return nil
                    }
                    return self.data
                },
                write: { data in
                    guard !self.refusesWrites else { return false }
                    self.data = data
                    return true
                }
            )
        }
    }

    /// The saved secrets, and which of them were read.
    final class Secrets: Sendable {
        let items: [KeychainService.SecretKind: String]
        private let asked = Mutex<[KeychainService.SecretKind]>([])

        init(_ items: [KeychainService.SecretKind: String]) { self.items = items }

        var reads: [KeychainService.SecretKind] { asked.withLock { $0 } }

        func read(_ kind: KeychainService.SecretKind) -> String? {
            asked.withLock { $0.append(kind) }
            return items[kind]
        }
    }

    private static let jump = SSHJumpHostProfile(host: "jump.example", username: "ops")
    private let file = TemporaryStoreFile()
    private let box = KeyBox()

    private func shop(driverID: String = "postgres") -> ConnectionProfile {
        ConnectionProfile(
            driverID: driverID, name: "Shop", host: "db.example", port: 5432, username: "app", tlsMode: "verifyFull",
            sshEnabled: true, sshHost: "bastion.example", sshPort: 22, sshUsername: "ops", sshJumpHosts: [Self.jump])
    }

    private func workspace(_ secrets: Secrets = Secrets([.database: "secret"])) throws -> WorkspaceViewModel {
        let vm = try WorkspaceViewModel(storePath: file.path, sealKeys: box.store)
        vm.secretReader = { kind, _ in secrets.read(kind) }
        vm.secretRemover = { _, _ in true }
        return vm
    }

    /// A workspace with `profile` saved and sealed.
    private func workspace(with profile: ConnectionProfile, _ secrets: Secrets = Secrets([.database: "secret"])) throws
        -> WorkspaceViewModel
    {
        let vm = try workspace(secrets)
        vm.save(profile: profile, secrets: ConnectionSecrets())
        // The first connection of a store is sealed when it is next used.
        _ = vm.savedProfile(id: profile.id)
        vm.reloadProfiles()
        return vm
    }

    private func change(_ vm: WorkspaceViewModel, _ assignment: String) throws {
        try #require(vm.store).executeForTesting("UPDATE connection_profile SET \(assignment)")
    }

    // MARK: The address

    nonisolated private static let addressChanges = [
        "host = 'other.example'", "port = 5433", "tlsMode = 'prefer'", "sshHost = 'other.example'",
        "sshJumpHosts = replace(sshJumpHosts, 'jump.example', 'other.example')",
    ]

    @Test(arguments: Self.addressChanges, ["postgres", "mongodb", "redis"])
    func aChangedAddressIsAskedAboutBeforeAnySecretIsRead(assignment: String, driverID: String) async throws {
        defer { file.remove() }
        let secrets = Secrets([.database: "secret", .ssh: "secret"])
        let profile = shop(driverID: driverID)
        let vm = try workspace(with: profile, secrets)
        try change(vm, assignment)

        await vm.connect(profile: profile)

        let question = try #require(vm.connectionQuestion)
        #expect(question.reason == .changed)
        #expect(question.profile.id == profile.id)
        #expect(question.message.contains(question.profile.shownAddress))
        #expect(!question.message.contains("…"))
        #expect(secrets.reads.isEmpty)
        #expect(!vm.isConnecting)
        #expect(vm.openSession == nil)
        await #expect(throws: ConnectionSeals.Refusal.self) { try await vm.verified(profile) }
    }

    @Test func theAddressNowIsShown() {
        var profile = shop()
        profile.database = "shop"
        profile.sshKeyPath = "/keys/ops"
        let lines = profile.shownAddress.split(separator: "\n").map(String.init)
        #expect(lines == [
            "postgres://db.example:5432/shop", "\(L("Username")): app", "TLS: verifyFull",
            "SSH: jump.example:22 (ops)", "SSH: bastion.example:22 (ops)", "SSH key: /keys/ops",
        ])
        profile.sshCertificatePath = "/keys/ops-cert.pub"
        #expect(profile.shownAddress.hasSuffix("SSH certificate: /keys/ops-cert.pub"))
        profile.host = "db.example\u{202E}"
        #expect(!profile.shownAddress.contains("\u{202E}"))
        for server in [KnownServer.withoutTLS, nil] {
            profile.remember(server)
            #expect(profile.shownAddress.contains("TLS: \(L("Automatic"))\n"))
        }
        profile.tlsIsAskedFor = true
        #expect(profile.shownAddress.contains("TLS: \(L("Automatic (the address asks for encryption)"))\n"))
    }

    /// The server of a libSQL address is the one that its driver dials.
    @Test(arguments: [
        ("https://one.example:443/x@two.example", "one.example", "https://one.example:443/x@two.example"),
        ("https://two.example:x@one.example", "one.example", "https://one.example"),
        ("two.example:x@one.example:8080", "one.example", "https://one.example:8080"),
        ("libsql://one.example?authToken=abc", "one.example", "libsql://one.example"),
        ("one.example:8080", "one.example", "one.example:8080"),
    ])
    func theServerOfALibSQLAddressIsShown(host: String, dialed: String, shown: String) {
        let profile = ConnectionProfile(driverID: "libsql", name: "Edge", host: host)
        #expect(ConnectionConfig.parseLibSQLEndpoint(host: profile.makeConfig(password: nil).host)?.host == dialed)
        #expect(profile.shownAddress.hasPrefix("libsql://\(shown)\n"))
    }

    /// What is confirmed is what a connect does with the row.
    @Test func theAddressLeavesNothingOut() throws {
        var profile = shop()
        profile.filePath = "/data/shop.sqlite"
        profile.tlsMode = "verifyFull, strict"
        profile.mongoAdditionalHosts = (1...40).map { "node\($0).example:27017" }.joined(separator: ",")
        let lines = profile.shownAddress.split(separator: "\n").map(String.init)
        #expect(lines.first == "postgres://db.example:5432")
        #expect(lines.contains("TLS: verifyFull, strict"))
        #expect(lines.contains("+: node40.example:27017"))
        let question = ConnectionQuestion(reason: .changed, profile: profile, target: nil, canConfirm: true)
        #expect(question.confirmTitle == L("Use the Saved Passwords…"))
        #expect(question.message.contains("postgres://db.example:5432"))
        #expect(!question.message.contains("node40.example"))
    }

    @Test func aFileIsShownAsItsBookmarkOpensIt() throws {
        let folder = FileManager.default.temporaryDirectory
        let other = folder.appendingPathComponent("\(UUID().uuidString).sqlite")
        try Data().write(to: other)
        defer { try? FileManager.default.removeItem(at: other) }
        var profile = ConnectionProfile(driverID: "sqlite", name: "File", filePath: "/data/shop.sqlite")
        #expect(profile.shownAddress == "/data/shop.sqlite")
        profile.fileBookmark = try other.bookmarkData()
        #expect(profile.shownAddress.hasPrefix("/data/shop.sqlite → /"))
        #expect(profile.shownAddress.hasSuffix(other.lastPathComponent))
    }

    @Test func textsThatAreNotStoredAreNamed() {
        var profile = shop()
        let words = "Does not keep the text of functions, procedures and triggers"
        #expect(!profile.shownProtection.contains(words))
        profile.keepsRoutineTexts = false
        #expect(profile.shownProtection.contains(words))
    }

    @Test func whatTheAppChangesRaisesNoQuestion() async throws {
        defer { file.remove() }
        var profile = shop()
        let vm = try workspace(with: profile)
        profile.host = "moved.example"
        profile.name = "Shop, new"
        profile.historyEnabled = false
        profile.asksForOwner = true
        #expect(await vm.saveEdited(profile: profile, secrets: ConnectionSecrets()))
        vm.save(profile: ConnectionProfile(driverID: "sqlite", name: "File", filePath: "/tmp/a.sqlite"), secrets: ConnectionSecrets())
        vm.moveProfiles(group: nil, from: IndexSet(integer: 1), to: 0)

        for saved in vm.profiles {
            let checked = try #require(await vm.checked(saved, target: nil))
            #expect(checked.usesSavedSecrets)
            #expect(checked.profile.protection == saved.protection)
        }
        #expect(vm.connectionQuestion == nil)
        #expect(vm.changedProtections.isEmpty)
        #expect(vm.profiles.first { $0.id == profile.id }?.host == "moved.example")
        #expect(vm.profiles.first { $0.id == profile.id }?.name == "Shop, new")
    }

    /// The checked row is the one to connect with, whatever the caller holds.
    @Test func aConnectWorksWithTheRowThatWasChecked() async throws {
        defer { file.remove() }
        let profile = shop()
        let vm = try workspace(with: profile)
        var other = profile
        other.host = "other.example"
        #expect(await vm.checked(other, target: nil)?.profile.host == "db.example")
    }

    /// An error of the store is no sign that the connection was deleted.
    @Test func aStoreThatDoesNotAnswerIsReported() async throws {
        defer { file.remove() }
        let profile = shop()
        let vm = try workspace(with: profile)
        try #require(vm.store).executeForTesting("ALTER TABLE connection_profile RENAME TO elsewhere")
        #expect(await vm.checked(profile, target: nil) == nil)
        #expect(vm.quickActionError != nil)
        #expect(vm.errorMessage == nil)
        #expect(vm.connectionQuestion == nil)
        let review = vm.review(of: profile)
        #expect(!review.usesSavedSecrets)
        #expect(review.notice != nil)
        #expect(review.refusal(profile, ConnectionSecrets()) != nil)
    }

    @Test func aDeletedConnectionIsReportedWithoutTheMainWindow() async throws {
        defer { file.remove() }
        let profile = shop()
        let vm = try workspace(with: profile)
        vm.newEditorTab()
        let tab = vm.detachTab(try #require(vm.activeTabID))
        vm.closeWorkspace()
        try #require(vm.store).deleteProfile(id: profile.id)
        #expect(await vm.checked(profile, target: nil) == nil)
        #expect(vm.quickActionError != nil)
        await vm.closingGraphWork?.value
        vm.closeDetachedTab(tab)
        await vm.closingGraphWork?.value
    }

    /// The person deleted the connection while it was opening.
    @Test func aConnectionDeletedDuringTheConnectIsNotReported() async throws {
        defer { file.remove() }
        let profile = shop()
        let vm = try workspace(with: profile)
        #expect(vm.beginConnect())
        _ = try? await vm.waiting { vm.cancelConnecting() } closing: { _ in }
        #expect(vm.wasStopped)
        try #require(vm.store).deleteProfile(id: profile.id)
        #expect(await vm.checked(profile, target: nil) == nil)
        #expect(vm.errorMessage == nil)
        #expect(vm.quickActionError == nil)
    }

    // MARK: Confirming it

    @Test func theSavedPasswordsAreAskedForAgain() throws {
        defer { file.remove() }
        let hosts = try SSHJumpHostSecret.encode([Self.jump.id: SSHJumpHostSecret(password: "hop", keyPassphrase: "phrase")])
        let vm = try workspace(with: shop(), Secrets([.database: "a", .ssh: "b", .sshJumpHosts: hosts]))
        try change(vm, "host = 'other.example'")
        let changed = try #require(try vm.store?.allProfiles().first)
        #expect(vm.review(of: changed).notice != nil)
        #expect(!vm.review(of: changed).usesSavedSecrets)

        let nothing = try #require(vm.refusal(toSave: changed, ConnectionSecrets()))
        for name in [L("Password"), L("SSH password"), "ops@jump.example:22"] { #expect(nothing.contains(name)) }
        let some = try #require(vm.refusal(toSave: changed, ConnectionSecrets(dbPassword: "new", sshPassword: "new")))
        #expect(!some.contains(L("SSH password")))
        #expect(some.contains("ops@jump.example:22"))

        let typedHosts = try SSHJumpHostSecret.encode([Self.jump.id: SSHJumpHostSecret(password: "new")])
        let all = ConnectionSecrets(dbPassword: "new", sshPassword: "new", sshJumpHosts: typedHosts)
        #expect(vm.refusal(toSave: changed, all) == nil)
        // What was not typed stays in the item that the jump hosts share.
        let completed = SSHJumpHostSecret.decode(vm.completed(all, for: changed, isSameServer: false).sshJumpHosts)
        #expect(completed == [Self.jump.id: SSHJumpHostSecret(password: "new", keyPassphrase: "phrase")])
    }

    @Test func nothingIsSavedUntilThePasswordIsTyped() async throws {
        defer { file.remove() }
        let vm = try workspace(with: shop())
        try change(vm, "host = 'other.example'")
        let changed = try #require(try vm.store?.allProfiles().first)
        #expect(await !vm.saveEdited(profile: changed, secrets: ConnectionSecrets()))
        #expect(vm.storeError != nil)
        #expect(await vm.checked(changed, target: nil) == nil)
    }

    @Test func aConnectionWithoutAPasswordIsConfirmedBySaving() async throws {
        defer { file.remove() }
        let vm = try workspace(with: shop(), Secrets([:]))
        try change(vm, "host = 'other.example'")
        let changed = try #require(try vm.store?.allProfiles().first)
        #expect(await vm.saveEdited(profile: changed, secrets: ConnectionSecrets()))
        #expect(await vm.checked(changed, target: nil)?.profile.host == "other.example")
    }

    /// The changed connection signs in with a key file, so none of the saved
    /// passwords was asked for again.
    @Test func aPasswordForTheEarlierServerDoesNotStay() async throws {
        defer { file.remove() }
        let hosts = try SSHJumpHostSecret.encode([Self.jump.id: SSHJumpHostSecret(password: "hop")])
        let vm = try workspace(with: shop(), Secrets([.ssh: "b", .sshJumpHosts: hosts]))
        var removed: [KeychainService.SecretKind] = []
        vm.secretRemover = { kinds, _ in
            removed += kinds
            return true
        }
        try change(vm, "sshHost = 'other.example', sshKeyPath = '/keys/other', sshJumpHosts = '[]'")
        let changed = try #require(try vm.store?.allProfiles().first)
        #expect(await vm.saveEdited(profile: changed, secrets: ConnectionSecrets()))
        #expect(Set(removed) == [.database, .ssh, .sshJumpHosts, .elasticsearchAPIKey])
        #expect(await vm.checked(changed, target: nil)?.usesSavedSecrets == true)
    }

    /// The way back for someone who does not know the password any more.
    @Test func anAddressPutBackKeepsItsPassword() async throws {
        defer { file.remove() }
        let profile = shop()
        let vm = try workspace(with: profile, Secrets([.database: "a", .ssh: "b"]))
        var removed: [KeychainService.SecretKind] = []
        vm.secretRemover = { kinds, _ in
            removed += kinds
            return true
        }
        try change(vm, "sshHost = 'other.example'")
        #expect(await vm.saveEdited(profile: profile, secrets: ConnectionSecrets()))
        #expect(removed.isEmpty)
        #expect(await vm.checked(profile, target: nil)?.usesSavedSecrets == true)
    }

    /// The fields of an open form keep the address they were filled with.
    @Test func aFormKeepsWhatItWasOpenedWith() throws {
        defer { file.remove() }
        let profile = shop()
        let vm = try workspace(with: profile)
        try change(vm, "host = 'other.example'")
        let review = vm.review(of: profile)
        let shown = try #require(review.profile)
        #expect(shown.host == "other.example")
        try change(vm, "host = 'db.example'")
        #expect(review.refusal(shown, ConnectionSecrets()) != nil)
        #expect(review.refusal(profile, ConnectionSecrets()) == nil)

        // A list that is out of date does not fill the form.
        #expect(vm.review(of: shown).profile?.host == "db.example")
        #expect(vm.review(of: shown).usesSavedSecrets)
    }

    @Test func aCopyOfAChangedConnectionIsAChangedOne() throws {
        defer { file.remove() }
        let vm = try workspace(with: shop())
        try change(vm, "host = 'other.example'")
        let store = try #require(vm.store)
        let key = try #require(try vm.seals.key(for: store))
        // The copy of the secrets reads the Keychain for an ID it does not have.
        vm.duplicate(profile: try #require(vm.profiles.first))
        let copies = try store.sealedConnections(key: key)
        #expect(copies.count == 2)
        #expect(copies.map(\.isAddressSealed) == [false, false])
        #expect(copies.map(\.isProtectionSealed) == [true, true])
    }

    // MARK: The protection

    @Test(arguments: [
        "isReadOnly = 0", "writeConfirmation = 'never'", "asksForOwner = 0", "envColor = NULL",
        "sshAcceptsNewHostKeys = 1", "historyEnabled = 0", "name = 'Shop live'",
    ])
    func aChangedProtectionCountsAsTheStrictestOne(assignment: String) async throws {
        defer { file.remove() }
        var profile = shop()
        profile.environment = .production
        profile.isReadOnly = true
        profile.asksForOwner = true
        let vm = try workspace(with: profile)
        try change(vm, assignment)

        let checked = try #require(await vm.checked(profile, target: nil))
        #expect(checked.usesSavedSecrets)
        for strict in [checked.profile, try #require(vm.profiles.first), try #require(vm.savedProfile(id: profile.id))] {
            #expect(strict.isReadOnly)
            #expect(strict.asksForOwner)
            #expect(strict.isProduction)
            #expect(strict.protection.confirmation == .everyWrite)
            #expect(!strict.sshAcceptsNewHostKeys)
        }
        #expect(vm.changedProtections == [profile.id])
        #expect(vm.review(of: checked.profile).notice != nil)
        #expect(vm.review(of: checked.profile).usesSavedSecrets)

        // Saving the form as it opened decides nothing about it.
        #expect(await vm.saveEdited(profile: checked.profile, secrets: ConnectionSecrets()))
        #expect(vm.changedProtections == [profile.id])
        let keep = try #require(vm.review(of: checked.profile).keepStrictest)
        try keep()
        #expect(vm.changedProtections.isEmpty)
        #expect(vm.savedProfile(id: profile.id)?.isReadOnly == true)
    }

    // MARK: Confirming what is stored

    /// Confirms, and may do something else before.
    private final class Confirms: OwnerCheck {
        private let asked = Mutex<[OwnerQuestion]>([])
        private let meanwhile: @Sendable () -> Void

        init(_ meanwhile: @escaping @Sendable () -> Void = {}) { self.meanwhile = meanwhile }

        var questions: [OwnerQuestion] { asked.withLock { $0 } }

        func confirms(_ question: OwnerQuestion) async -> Bool {
            asked.withLock { $0.append(question) }
            meanwhile()
            return true
        }
    }

    /// A workspace with a key and two connections of a restored store.
    private func restoredWorkspace(_ secrets: Secrets) throws -> (WorkspaceViewModel, [ConnectionProfile]) {
        let vm = try workspace(with: shop(), secrets)
        let store = try #require(vm.store)
        var staging = shop()
        staging.name = "Restored"
        staging.environment = .staging
        staging.sortOrder = 1
        let second = ConnectionProfile(driverID: "sqlite", name: "File", sortOrder: 2, filePath: "/tmp/a.sqlite")
        for restored in [staging, second] { try store.save(restored) }
        vm.reloadProfiles()
        return (vm, [staging, second])
    }

    @Test func oneAnswerConfirmsEveryConnection() async throws {
        defer { file.remove() }
        let (vm, restored) = try restoredWorkspace(Secrets([.database: "secret"]))
        #expect(await vm.checked(restored[1], target: nil) == nil)
        let question = try #require(vm.connectionQuestion)
        let list = try #require(vm.unconfirmedConnections(after: question, first: question.profile.id)).connections
        #expect(list.map(\.stored.name) == ["File", "Restored"])
        #expect(list.allSatisfy { !$0.wasChanged })

        let owner = Confirms()
        let confirmed = try await OwnerAuthentication.$standIn.withValue(owner) { try await vm.confirmConnections(list) }
        #expect(confirmed == Set(restored.map(\.id)))
        #expect(owner.questions == [OwnerQuestion(connectionName: "File", action: .useSaved(others: 1))])
        #expect(vm.unconfirmedConnections() == nil)
        #expect(vm.changedProtections.isEmpty)
        let staging = try #require(await vm.checked(restored[0], target: nil))
        #expect(staging.usesSavedSecrets)
        #expect(staging.profile.environment == .staging)
        #expect(!staging.profile.asksForOwner)
    }

    /// One answer for a long list does not take a new address along.
    @Test func onlyWhatWasAskedAboutStartsChecked() throws {
        defer { file.remove() }
        let (vm, restored) = try restoredWorkspace(Secrets([:]))
        try #require(vm.store).executeForTesting("UPDATE connection_profile SET host = 'other.example' WHERE name = 'Shop'")
        let shop = try #require(vm.profiles.first { $0.name == "Shop" }).id

        let list = try #require(vm.unconfirmedConnections(first: restored[1].id))
        #expect(list.connections.map(\.stored.name) == ["File", "Shop", "Restored"])
        #expect(list.leftOut == [shop, restored[0].id])
        let asked = try #require(vm.unconfirmedConnections(first: shop))
        #expect(asked.leftOut == Set(restored.map(\.id)))
    }

    /// No row has a seal, so none stands out.
    @Test func aRestoredStoreIsConfirmedAtOnce() throws {
        defer { file.remove() }
        let (vm, _) = try restoredWorkspace(Secrets([:]))
        try change(vm, "addressSeal = NULL, protectionSeal = NULL")
        let list = try #require(vm.unconfirmedConnections())
        #expect(list.connections.count == 3)
        #expect(list.leftOut.isEmpty)
    }

    /// The store came from a Mac with a key of its own.
    @Test func dataOfAnotherMacIsConfirmedAtOnce() throws {
        defer { file.remove() }
        let store = try BerryStore(path: file.path)
        let other = SymmetricKey(size: .bits256)
        for name in ["One", "Two"] {
            try store.save(ConnectionProfile(driverID: "postgres", name: name, host: "db.example"), key: other)
        }
        box.data = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let list = try #require(try workspace().unconfirmedConnections())
        #expect(list.connections.map(\.wasChanged) == [true, true])
        #expect(list.leftOut.isEmpty)
    }

    @Test func nothingIsConfirmedWithoutTheOwner() async throws {
        defer { file.remove() }
        let (vm, _) = try restoredWorkspace(Secrets([:]))
        let list = try #require(vm.unconfirmedConnections()).connections
        let answer = try await OwnerAuthentication.$standIn.withValue(Refuses()) { try await vm.confirmConnections(list) }
        #expect(answer == nil)
        #expect(vm.unconfirmedConnections()?.connections.count == 2)
    }

    @Test func aStoreThatFailsDuringTheQuestionIsReported() async throws {
        defer { file.remove() }
        let (vm, restored) = try restoredWorkspace(Secrets([:]))
        let store = try #require(vm.store)
        let list = try #require(vm.unconfirmedConnections()).connections
        // Its protection alone is open, so its form can keep the strictest one.
        try change(vm, "writeConfirmation = 'never'")
        let sealed = try #require(vm.profiles.first { profile in !restored.contains { $0.id == profile.id } })
        let keep = try #require(vm.review(of: sealed).keepStrictest)
        let owner = Confirms { try? store.executeForTesting("ALTER TABLE connection_profile RENAME TO elsewhere") }
        await #expect(throws: (any Error).self) {
            try await OwnerAuthentication.$standIn.withValue(owner) { try await vm.confirmConnections(list) }
        }
        #expect(owner.questions.count == 1)
        #expect(throws: (any Error).self) { try keep() }
    }

    /// The person confirms what was on the screen.
    @Test func aRowThatIsWrittenDuringTheQuestionStaysOpen() async throws {
        defer { file.remove() }
        let (vm, restored) = try restoredWorkspace(Secrets([:]))
        let store = try #require(vm.store)
        let list = try #require(vm.unconfirmedConnections()).connections
        let owner = Confirms {
            try? store.executeForTesting("UPDATE connection_profile SET host = 'late.example' WHERE name = 'Restored'")
        }
        let confirmed = try await OwnerAuthentication.$standIn.withValue(owner) { try await vm.confirmConnections(list) }
        #expect(confirmed == [restored[1].id])
        #expect(vm.unconfirmedConnections()?.connections.map(\.stored.host) == ["late.example"])
    }

    /// The label and the levels of a restored connection are the person's own.
    @Test func savingTheFormKeepsAStoredProtection() async throws {
        defer { file.remove() }
        let (vm, restored) = try restoredWorkspace(Secrets([:]))
        let id = restored[0].id
        let review = vm.review(of: restored[0])
        #expect(review.notice?.contains(restored[0].shownProtection) == true)
        var form = try #require(review.profile)
        #expect(form.isProduction)
        form.name = "Renamed"
        #expect(await vm.saveEdited(profile: form, secrets: ConnectionSecrets()))
        let stored = try #require(try vm.store?.connectionProfile(id: id))
        #expect(stored.name == "Renamed")
        #expect(stored.hasProtection(of: restored[0]))
        #expect(vm.savedProfile(id: id)?.isProduction == true)
        #expect(await vm.checked(stored, target: nil)?.usesSavedSecrets == true)

        // One that the person sets takes its place.
        form.isReadOnly = false
        #expect(await vm.saveEdited(profile: form, secrets: ConnectionSecrets()))
        let chosen = try #require(vm.savedProfile(id: id))
        #expect(chosen.hasProtection(of: form))
        #expect(vm.changedProtections == [restored[1].id])
    }

    // MARK: The texts of the routines

    /// The connection with one routine whose text is stored.
    private func workspaceWithText(driverID: String = "postgres") throws -> (WorkspaceViewModel, ConnectionProfile) {
        let profile = shop(driverID: driverID), vm = try workspace(with: profile)
        try #require(vm.store).executeForTesting(
            """
            INSERT INTO schema_routine (profileID, database, name, kind, onDatabase, onTable, firstSeen, facts, text)
            SELECT id, 'public', 'total', 'function', '', '', '2026-12-01', '{}', 'SELECT 1' FROM connection_profile
            """)
        return (vm, profile)
    }

    private func texts(_ vm: WorkspaceViewModel) throws -> Int {
        try #require(vm.store).fetchForTesting("SELECT 1 FROM schema_routine WHERE text IS NOT NULL").count
    }

    /// The strictest settings keep no texts, so both ways that store them
    /// delete those that are there.
    @Test func theFormSaysThatTheStrictestSettingsDeleteTheTexts() async throws {
        defer { file.remove() }
        let (vm, profile) = try workspaceWithText()
        #expect(!vm.review(of: profile).strictestDeletesTexts)
        try change(vm, "isReadOnly = 1")
        let review = vm.review(of: profile), opened = try #require(review.profile)
        #expect(review.strictestDeletesTexts && review.keepStrictest != nil)

        // To save the form as it opened leaves the stored protection alone.
        var edited = opened
        edited.name = "Renamed"
        #expect(!review.deletesTexts(saving: edited, opened: opened))
        #expect(await vm.saveEdited(profile: edited, secrets: ConnectionSecrets(), opened: opened))
        #expect(try texts(vm) == 1)

        // Any other protection takes the strictest settings along.
        edited.sshAcceptsNewHostKeys = true
        #expect(review.deletesTexts(saving: edited, opened: opened))
        var keeping = edited
        keeping.keepsRoutineTexts = true
        #expect(!review.deletesTexts(saving: keeping, opened: opened))
        #expect(await vm.saveEdited(profile: edited, secrets: ConnectionSecrets(), opened: opened))
        #expect(try texts(vm) == 0)
        #expect(vm.review(of: profile).notice == nil && !vm.review(of: profile).strictestDeletesTexts)
    }

    @Test func aChangedAddressSaysTooThatTheTextsGo() throws {
        defer { file.remove() }
        let (vm, profile) = try workspaceWithText()
        try change(vm, "host = 'other.example'")
        #expect(!vm.review(of: profile).strictestDeletesTexts, "its own protection is still known")
        try change(vm, "isReadOnly = 1")
        let review = vm.review(of: profile), opened = try #require(review.profile)
        #expect(review.strictestDeletesTexts && review.keepStrictest == nil)
        var edited = opened
        edited.isReadOnly = false
        #expect(review.deletesTexts(saving: edited, opened: opened))
    }

    @Test func aFormWithoutTextsToDeleteSaysNothing() throws {
        defer { file.remove() }
        // This kind of database has no routines.
        let (vm, profile) = try workspaceWithText(driverID: "redis")
        try change(vm, "isReadOnly = 1")
        let review = vm.review(of: profile)
        #expect(review.notice != nil && !review.strictestDeletesTexts)

        var off = shop(), on = off
        off.keepsRoutineTexts = false
        on.isReadOnly = true
        #expect(ConnectionReview().deletesTexts(saving: off, opened: on))
        #expect(!ConnectionReview().deletesTexts(saving: off, opened: off))
        #expect(!ConnectionReview().deletesTexts(saving: on, opened: on))
        #expect(!ConnectionReview().deletesTexts(saving: off, opened: nil))
    }

    /// The setting is stored after everything else, since the texts go with it
    /// and do not come back.
    @Test func aSaveThatIsTakenBackKeepsTheTexts() throws {
        defer { file.remove() }
        let (vm, profile) = try workspaceWithText()
        var edited = profile
        edited.keepsRoutineTexts = false
        edited.sshHost = "other.example"
        vm.secretRemover = { _, _ in false }
        vm.save(profile: edited, secrets: ConnectionSecrets())
        #expect(vm.storeError != nil)
        #expect(vm.savedProfile(id: profile.id)?.keepsRoutineTexts == true)
        #expect(try texts(vm) == 1)

        vm.secretRemover = { _, _ in true }
        vm.save(profile: edited, secrets: ConnectionSecrets())
        let saved = try #require(vm.savedProfile(id: profile.id))
        #expect(!saved.keepsRoutineTexts && saved.sshHost == "other.example")
        #expect(vm.profiles.first?.keepsRoutineTexts == false && vm.changedProtections.isEmpty)
        #expect(try texts(vm) == 0)
    }

    /// The form shows the option as it was when it opened.
    @Test func textsTurnedOnMeanwhileStay() async throws {
        defer { file.remove() }
        let (vm, on) = try workspaceWithText()
        var opened = on
        opened.keepsRoutineTexts = false
        var edited = opened
        edited.name = "Renamed"
        #expect(await vm.saveEdited(profile: edited, secrets: ConnectionSecrets(), opened: opened))
        let saved = try #require(vm.savedProfile(id: on.id))
        #expect(saved.name == "Renamed" && saved.keepsRoutineTexts)
        #expect(try texts(vm) == 1)
    }

    private final class Refuses: OwnerCheck, @unchecked Sendable {
        var asked = 0
        let isPossible: Bool

        init(isPossible: Bool = true) { self.isPossible = isPossible }

        func confirms(_ question: OwnerQuestion) async -> Bool {
            asked += 1
            return false
        }
    }

    /// The check of the owner cannot be taken away by way of the file.
    @Test func aChangedProtectionIsLoosenedOnlyByTheOwner() async throws {
        defer { file.remove() }
        let profile = shop()
        let vm = try workspace(with: profile)
        try change(vm, "writeConfirmation = 'never'")
        let owner = Refuses()
        let isSaved = await OwnerAuthentication.$standIn.withValue(owner) {
            await vm.saveEdited(profile: profile, secrets: ConnectionSecrets())
        }
        #expect(!isSaved)
        #expect(owner.asked == 1)
    }

    /// Nobody could answer there, so the strictest protection would stay.
    @Test(arguments: [false, true])
    func anAccountWithoutAPasswordCanSetTheProtectionAgain(isOwnersChoice: Bool) async throws {
        defer { file.remove() }
        var profile = shop()
        profile.asksForOwner = isOwnersChoice
        let vm = try workspace(with: profile)
        try change(vm, "writeConfirmation = 'never'")
        var edited = profile
        edited.asksForOwner = false
        let owner = Refuses(isPossible: false)
        let isSaved = await OwnerAuthentication.$standIn.withValue(owner) {
            await vm.saveEdited(profile: edited, secrets: ConnectionSecrets())
        }
        // A check that was chosen is not taken away without being asked.
        #expect(isSaved == !isOwnersChoice)
        #expect(owner.asked == (isOwnersChoice ? 1 : 0))
        #expect(vm.savedProfile(id: profile.id)?.asksForOwner == isOwnersChoice)
    }

    @Test func assistantSettingsThatTheAppDidNotSaveAreOff() throws {
        defer { file.remove() }
        let profile = shop()
        let vm = try workspace(with: profile)
        let setting = AIConnectionSetting(
            profileID: profile.id, aiEnabled: true, allowSampleRows: false, autoApproveSelects: false, consentGiven: true)
        vm.saveAISetting(setting)
        #expect(vm.loadAISetting(profileID: profile.id)?.aiEnabled == true)
        #expect(vm.assistantSettingsProblem(profileID: profile.id) == nil)
        #expect(vm.assistantSettingsProblem(profileID: UUID()) == nil)

        try #require(vm.store).executeForTesting("UPDATE ai_connection_setting SET autoApproveSelects = 1")
        #expect(vm.assistantSettingsProblem(profileID: profile.id) != nil)
        let strict = try #require(vm.loadAISetting(profileID: profile.id))
        #expect(!strict.aiEnabled)
        #expect(!strict.autoApproveSelects)
        vm.saveAISetting(setting)
        #expect(vm.loadAISetting(profileID: profile.id)?.aiEnabled == true)
        #expect(vm.assistantSettingsProblem(profileID: profile.id) == nil)
    }

    // MARK: The window that asks

    @Test func theQuestionIsShownWhereThePersonConnects() throws {
        defer { file.remove() }
        let vm = try workspace(with: shop())
        vm.newEditorTab()
        let tab = vm.detachTab(try #require(vm.activeTabID))
        #expect(vm.sshPlace == nil)
        vm.chosenSSHPlace = tab
        #expect(vm.sshPlace == tab)
        vm.closeDetachedTab(tab)
        #expect(vm.sshPlace == nil)
    }

    @Test(arguments: [false, true])
    func aQuestionEndsWithTheMainWindowThatShowsIt(isInOwnWindow: Bool) async throws {
        defer { file.remove() }
        let profile = shop()
        let vm = try workspace(with: profile)
        try change(vm, "host = 'other.example'")
        vm.newEditorTab()
        let tab = vm.detachTab(try #require(vm.activeTabID))
        vm.chosenSSHPlace = isInOwnWindow ? tab : nil
        #expect(await vm.checked(profile, target: nil) == nil)
        vm.closeWorkspace()
        #expect((vm.connectionQuestion != nil) == isInOwnWindow)
        #expect(vm.sshPlace == tab)
        await vm.closingGraphWork?.value
        vm.closeDetachedTab(tab)
        await vm.closingGraphWork?.value
    }

    // MARK: The key

    /// Connections of an earlier version have no seal yet.
    @Test func theFirstStartSealsWithoutAQuestion() async throws {
        defer { file.remove() }
        let profile = shop()
        try BerryStore(path: file.path).save(profile)
        let vm = try workspace()
        await vm.loadSeals()
        #expect(box.data?.count == 32)
        #expect(await vm.checked(profile, target: nil)?.usesSavedSecrets == true)

        // A second window finds the key.
        let key = box.data
        let other = try workspace()
        #expect(await other.checked(profile, target: nil)?.usesSavedSecrets == true)
        #expect(box.data == key)
    }

    /// Two copies of the app start at the same moment.
    @Test func aKeyThatAnotherCopyMakesMeanwhileCounts() throws {
        defer { file.remove() }
        let store = try BerryStore(path: file.path)
        let profile = shop()
        let other = SymmetricKey(size: .bits256)
        try store.save(profile, key: other)
        let data = other.withUnsafeBytes { Data($0) }
        box.data = data
        box.emptyReads = 1
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let seals = ConnectionSeals(keys: box.store, lockFolder: folder)
        guard case .passed(let checked, unconfirmed: .none) = seals.check(profile, in: store) else {
            Issue.record("The key of the other copy has to fit.")
            return
        }
        #expect(checked.host == profile.host)
        #expect(box.data == data)
        let lock = folder.appendingPathComponent(DataDirectoryMigration.lockFileName)
        #expect(FileManager.default.fileExists(atPath: lock.path))
    }

    @Test func aRowWithoutASealIsAskedAboutOnceThereIsAKey() async throws {
        defer { file.remove() }
        let vm = try workspace(with: shop())
        let restored = ConnectionProfile(driverID: "postgres", name: "Restored", host: "db.example")
        try #require(vm.store).save(restored)
        #expect(await vm.checked(restored, target: nil) == nil)
        #expect(vm.connectionQuestion?.reason == .neverSealed)
    }

    @Test func aKeyThatCannotBeStoredChangesNothing() async throws {
        defer { file.remove() }
        let profile = shop()
        try BerryStore(path: file.path).save(profile)
        box.refusesWrites = true
        let vm = try workspace()
        #expect(await vm.checked(profile, target: nil)?.usesSavedSecrets == true)
        #expect(box.data == nil)

        box.refusesWrites = false
        let next = try workspace()
        #expect(await next.checked(profile, target: nil)?.usesSavedSecrets == true)
        #expect(box.data != nil)
    }

    @Test func aLockedKeychainIsAskedAboutAndLocksNobodyOut() async throws {
        defer { file.remove() }
        let profile = shop()
        _ = try workspace(with: profile)
        let secrets = Secrets([.database: "secret"])
        let vm = try workspace(secrets)
        box.isLocked = true
        #expect(await vm.checked(profile, target: nil) == nil)
        #expect(vm.connectionQuestion?.reason == .locked)
        #expect(vm.refusal(toSave: profile, ConnectionSecrets()) != nil)
        #expect(vm.assistantSettingsProblem(profileID: profile.id) != nil)

        vm.connectsWithoutSecrets = vm.connectionQuestion?.profile
        let without = try #require(await vm.checked(profile, target: nil))
        #expect(!without.usesSavedSecrets)
        #expect(without.profile.isReadOnly)
        #expect(await vm.savedSecrets(for: without).password == nil)
        #expect(secrets.reads.isEmpty)
        // It was chosen for the address that was shown.
        var moved = profile
        moved.host = "other.example"
        vm.connectionQuestion = nil
        #expect(await vm.checked(moved, target: nil) == nil)
        #expect(vm.connectionQuestion?.profile.host == "other.example")

        box.isLocked = false
        #expect(await vm.checked(profile, target: nil)?.usesSavedSecrets == true)
    }

    /// Only what the person said about the server in this window counts.
    @Test func aLockedKeychainVouchesForNoServer() async throws {
        defer { file.remove() }
        var profile = shop()
        profile.remember(.withoutTLS)
        _ = try workspace(with: profile)
        box.isLocked = true
        let vm = try workspace()
        #expect(await vm.checked(profile, target: nil) == nil)
        vm.connectsWithoutSecrets = vm.connectionQuestion?.profile

        let asked = try #require(await vm.checked(profile, target: nil)).profile
        #expect(asked.recognition == .new)
        vm.keepServerAnswer(.encryptedOnly(subject: nil), for: asked)
        let answered = try #require(await vm.checked(profile, target: nil)).profile
        #expect(answered.recognition == .known(.encryptedOnly(subject: nil)))

        box.isLocked = false
        #expect(await vm.checked(profile, target: nil)?.profile.recognition == .known(.withoutTLS))
    }

    /// It was given while no saved password was sent.
    @Test func anAnswerForAConnectionWithoutPasswordsEndsWithIt() async throws {
        defer { file.remove() }
        var profile = shop()
        profile.remember(nil)
        _ = try workspace(with: profile)
        box.isLocked = true
        let vm = try workspace()
        #expect(await vm.checked(profile, target: nil) == nil)
        vm.connectsWithoutSecrets = vm.connectionQuestion?.profile
        let asked = try #require(await vm.checked(profile, target: nil)).profile
        vm.keepServerAnswer(.withoutTLS, for: asked)
        #expect(await vm.checked(profile, target: nil)?.profile.recognition == .known(.withoutTLS))
        // Another connection was opened that way since.
        vm.connectsWithoutSecrets = nil

        box.isLocked = false
        let unlocked = try #require(await vm.checked(profile, target: nil))
        #expect(unlocked.usesSavedSecrets)
        #expect(unlocked.profile.recognition == .new)
        // One that could not be stored counts from now on.
        vm.keepServerAnswer(.withoutTLS, for: unlocked.profile)
        #expect(await vm.checked(profile, target: nil)?.profile.recognition == .known(.withoutTLS))
    }

    @Test func aKeyThatIsNoKeyIsReplacedAndEveryConnectionConfirmed() async throws {
        defer { file.remove() }
        let profile = shop()
        try BerryStore(path: file.path).save(profile)
        box.data = Data([1, 2, 3])
        let vm = try workspace()
        #expect(await vm.checked(profile, target: nil) == nil)
        #expect(box.data?.count == 32)
    }

    // MARK: Coding agents

    /// Saving a project seals the address its live reads go to.
    @Test func aProjectGetsLiveReadsOnlyOnAConfirmedAddress() async throws {
        defer { file.remove() }
        let profile = shop()
        let vm = try workspace(with: profile)
        let store = try #require(vm.store)
        let model = MCPProjectsSettingsModel(
            store: store, keyStore: KeyBox().store,
            auditKeyStore: MCPAuditKeyStore(read: { nil }, write: { _ in true }), helperURL: nil
        )
        model.connectionSeals = vm.seals
        var draft = model.draftForNewProject()
        draft.name = "Billing"
        draft.profileIDs = [profile.id]
        draft.access[profile.id] = .init(liveRead: true, redactedColumns: [])
        try change(vm, "writeConfirmation = 'never'")
        #expect(!model.save(draft))
        try change(vm, "writeConfirmation = NULL, host = 'other.example'")

        #expect(!model.save(draft))
        #expect(model.errorMessage?.contains("Shop") == true)
        #expect(try store.mcpProjects().isEmpty)
        await model.checkPrivileges(of: profile.id)
        guard case .failed? = model.privilegeStates[profile.id] else {
            Issue.record("The check has to refuse the connection.")
            return
        }
    }
}
