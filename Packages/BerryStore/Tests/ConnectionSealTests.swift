import BerryDriverKit
import CryptoKit
import Foundation
import GRDB
import Testing

@testable import BerryStore

/// A row of the store file, written by the app or by something else.
@Suite("Seals of saved connections")
struct ConnectionSealTests {
    private let key = SymmetricKey(size: .bits256)
    private let jump = SSHJumpHostProfile(
        id: UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!, host: "jump.example", username: "ops")

    private func makeStore() throws -> (BerryStore, ConnectionProfile) {
        let store = try BerryStore(path: ":memory:")
        var profile = ConnectionProfile(
            driverID: "postgres", name: "Shop", host: "db.example", port: 5432, username: "app", database: "shop",
            tlsMode: "verifyFull", tlsCACertPath: "/certs/ca.pem", sshEnabled: true, sshHost: "bastion.example",
            sshPort: 22, sshUsername: "ops", sshJumpHosts: [jump])
        profile.environment = .staging
        profile.writeConfirmation = WriteConfirmation.destructive.rawValue
        try store.save(profile, key: key)
        return (store, profile)
    }

    private func change(_ store: BerryStore, _ assignment: String) throws {
        try store.executeForTesting("UPDATE connection_profile SET \(assignment)")
    }

    private func connection(_ store: BerryStore) throws -> SealedConnection {
        try #require(try store.sealedConnections(key: key).first)
    }

    @Test func whatTheAppSavedIsSealed() throws {
        let (store, profile) = try makeStore()
        let saved = try connection(store)
        #expect(saved.isAddressSealed)
        #expect(saved.isProtectionSealed)
        #expect(saved.profile.id == profile.id)
        #expect(saved.profile.protection == profile.protection)
        #expect(try store.sealedConnection(id: profile.id, key: key)?.isAddressSealed == true)
    }

    @Test(arguments: [
        "host = 'other.example'", "port = 5433", "username = 'other'", "database = 'other'", "driverID = 'mysql'",
        "tlsMode = 'prefer'", "tlsCACertPath = '/certs/other.pem'", "tlsCACertBookmark = x'01'", "sshEnabled = 0",
        "sshHost = 'other.example'", "sshPort = 2222", "sshUsername = 'root'", "sshKeyPath = '/keys/other'",
        "sshConfigHost = 'other'", "mongoAdditionalHosts = 'other.example:27017'",
        "sshJumpHosts = replace(sshJumpHosts, 'jump.example', 'other.example')",
        "sshJumpHosts = replace(sshJumpHosts, '000000000001', '000000000002')", "sshJumpHosts = '[]'",
        "tlsIsChosen = 1", "tlsKnownServer = '{}'", "tlsIsAskedFor = 1",
        "addressSeal = NULL", "addressSeal = protectionSeal",
    ])
    func anAddressWrittenByAnythingElseIsNotSealed(assignment: String) throws {
        let (store, _) = try makeStore()
        try change(store, assignment)
        let changed = try connection(store)
        #expect(!changed.isAddressSealed)
        #expect(changed.isProtectionSealed)
    }

    @Test(arguments: [
        "isReadOnly = 1", "writeConfirmation = 'never'", "writeConfirmation = NULL", "asksForOwner = 1",
        "envColor = NULL", "environmentName = 'x'", "sshAcceptsNewHostKeys = 1", "protectionSeal = NULL",
        "name = 'Other'", "historyEnabled = 0", "keepsRoutineTexts = 0",
    ])
    func aProtectionWrittenByAnythingElseCountsAsTheStrictestOne(assignment: String) throws {
        let (store, _) = try makeStore()
        try change(store, assignment)
        let changed = try connection(store)
        #expect(changed.isAddressSealed)
        #expect(!changed.isProtectionSealed)
        let profile = changed.profile
        #expect(profile.isReadOnly)
        #expect(profile.asksForOwner)
        #expect(profile.isProduction)
        #expect(profile.protection.confirmation == .everyWrite)
        #expect(!profile.sshAcceptsNewHostKeys)
        #expect(!profile.historyEnabled)
        #expect(!profile.keepsRoutineTexts)
    }

    /// The text that version 1.4.0 seals, written out here so that it does not
    /// come from the code under test.
    @Test func aSealOfTheReleasedVersionStaysValid() throws {
        let (store, profile) = try makeStore()
        let sealed = """
            {"asksForOwner":false,"domain":"berrydb.connection.protection.v1","envColor":"staging","historyEnabled":true,\
            "isReadOnly":false,"name":"Shop","profileID":"\(profile.id.uuidString)","sshAcceptsNewHostKeys":false,\
            "writeConfirmation":"destructive"}
            """
        try store.executeForTesting(
            "UPDATE connection_profile SET protectionSeal = ?", arguments: [MCPAccessIntegrity.tag(Data(sealed.utf8), key: key)]
        )
        let saved = try connection(store)
        #expect(saved.isProtectionSealed)
        #expect(saved.profile.keepsRoutineTexts)
    }

    @Test func turningTextsBackOnFromOutsideBreaksTheSeal() throws {
        let (store, profile) = try makeStore()
        try store.updateConnection(id: profile.id, key: key) { $0.keepsRoutineTexts = false }
        #expect(try connection(store).isProtectionSealed)
        #expect(try !connection(store).profile.hasProtection(of: profile))

        try change(store, "keepsRoutineTexts = 1")
        let changed = try connection(store)
        #expect(!changed.isProtectionSealed)
        #expect(!changed.profile.keepsRoutineTexts)
    }

    @Test(arguments: ["groupName = 'Team'", "sortOrder = 9"])
    func whereItIsListedIsNotCovered(assignment: String) throws {
        let (store, _) = try makeStore()
        try change(store, assignment)
        let saved = try connection(store)
        #expect(saved.isAddressSealed)
        #expect(saved.isProtectionSealed)
    }

    /// The seal of one connection does not count for another.
    @Test func aSealBelongsToItsConnection() throws {
        let (store, profile) = try makeStore()
        var other = profile
        other.id = UUID()
        other.host = "other.example"
        try store.save(other, key: key)
        try store.executeForTesting(
            """
            UPDATE connection_profile SET (host, addressSeal) =
                (SELECT host, addressSeal FROM connection_profile WHERE id = ?)
            WHERE id = ?
            """, arguments: [other.id, profile.id])
        #expect(try store.sealedConnection(id: profile.id, key: key)?.isAddressSealed == false)
    }

    @Test func anAddressPutBackIsRecognised() throws {
        let (store, profile) = try makeStore()
        try change(store, "host = 'other.example'")
        let changed = try connection(store)
        #expect(changed.wasSealed(at: profile))
        #expect(!changed.wasSealed(at: changed.stored))
    }

    // MARK: What is remembered of the server

    private func makeAutomatic(asksForTLS: Bool? = nil) throws -> (BerryStore, ConnectionProfile) {
        let store = try BerryStore(path: ":memory:")
        var profile = ConnectionProfile(driverID: "postgres", name: "Shop", host: "db.example", username: "app")
        profile.tlsIsAskedFor = asksForTLS
        profile.remember(nil)
        try store.save(profile, key: key)
        return (store, profile)
    }

    @Test func rememberingAServerKeepsTheSeal() throws {
        let (store, profile) = try makeAutomatic()
        #expect(try store.remember(.verified, for: profile, sealKey: key, key: { nil }))
        #expect(try connection(store).isAddressSealed)
        #expect(try connection(store).stored.recognition == .known(.verified))

        try change(store, "username = 'other'")
        #expect(try store.remember(.withoutTLS, for: profile, sealKey: key, key: { nil }))
        #expect(try !connection(store).isAddressSealed)
        try change(store, "username = 'app'")
        #expect(try !connection(store).isAddressSealed)
    }

    @Test func whatTheAddressAsksForIsSealed() throws {
        let (store, _) = try makeAutomatic(asksForTLS: true)
        #expect(try connection(store).isAddressSealed)
        try change(store, "tlsIsAskedFor = NULL")
        #expect(try !connection(store).isAddressSealed)
    }

    @Test func aConfirmedAddressMeetsItsServerAnew() throws {
        let (store, profile) = try makeAutomatic(asksForTLS: true)
        try store.remember(.verified, for: profile, sealKey: key, key: { nil })
        try change(store, "host = 'other.example'")
        #expect(try store.confirm([try connection(store)], key: key) == [profile.id])
        let confirmed = try connection(store)
        #expect(confirmed.isAddressSealed)
        #expect(confirmed.stored.recognition == .new)
        #expect(confirmed.stored.tlsIsAskedFor == true)
    }

    /// The editor may hold a connection from before its server was met, or one
    /// that forgot a server it could not check.
    @Test func anEditedConnectionTakesOnlyASealedServer() throws {
        let (store, profile) = try makeAutomatic()
        try store.remember(.verified, for: profile, sealKey: key, key: { nil })
        var edited = profile
        edited.settleServer(replacing: try connection(store))
        #expect(edited.recognition == .known(.verified))

        try change(store, "username = 'other'")
        let changed = try connection(store)
        #expect(changed.wasSealed(at: profile))
        #expect(!changed.wasSealed(at: changed.stored))
        var taken = changed.stored
        taken.settleServer(replacing: changed)
        #expect(taken.recognition == .new)
    }

    // MARK: Writing

    @Test func aChangeOfTheAppKeepsWhatWasSealed() throws {
        let (store, profile) = try makeStore()
        try store.updateConnection(id: profile.id, key: key) { $0.tlsCACertPath = "/certs/moved.pem" }
        #expect(try connection(store).isAddressSealed)
        #expect(try connection(store).stored.tlsCACertPath == "/certs/moved.pem")

        try change(store, "host = 'other.example', isReadOnly = 1")
        try store.updateConnection(id: profile.id, key: key) { $0.tlsCACertPath = "/certs/again.pem" }
        #expect(try !connection(store).isAddressSealed)
        #expect(try !connection(store).isProtectionSealed)
    }

    /// Only what the person saw is confirmed.
    @Test func aConfirmedConnectionIsSealedAsItIsStored() throws {
        let (store, profile) = try makeStore()
        let other = ConnectionProfile(driverID: "mysql", name: "Second", sortOrder: 1, host: "db.example")
        try store.save(other)
        try change(store, "host = 'restored.example', isReadOnly = 1")
        let shown = try store.sealedConnections(key: key)
        #expect(shown.map(\.isConfirmed) == [false, false])
        #expect(shown.map(\.wasChanged) == [true, false])

        try store.executeForTesting("UPDATE connection_profile SET host = 'late.example' WHERE id = ?", arguments: [other.id])
        #expect(try store.confirm(shown, key: key) == [profile.id])
        let list = try store.sealedConnections(key: key)
        #expect(list.map(\.isAddressSealed) == [true, false])
        #expect(list.map(\.isProtectionSealed) == [true, false])
        let confirmed = try #require(list.first?.profile)
        #expect(confirmed.host == "restored.example")
        #expect(confirmed.environment == .staging)
        #expect(confirmed.isReadOnly)
        #expect(!confirmed.asksForOwner)
    }

    @Test func aProtectionThatIsNotSealedKeepsItsOldSeal() throws {
        let (store, profile) = try makeStore()
        try change(store, "isReadOnly = 1")
        let changed = try connection(store).stored
        try store.save(changed, sealingProtection: false, key: key)
        #expect(try !connection(store).isProtectionSealed)
        try change(store, "isReadOnly = 0")
        #expect(try connection(store).isProtectionSealed)
        #expect(try connection(store).profile.hasProtection(of: profile))
    }

    @Test func theStrictestProtectionCanBeKept() throws {
        let (store, profile) = try makeStore()
        try change(store, "host = 'other.example', isReadOnly = 1")
        let shown = try connection(store)
        #expect(try store.keepStrictProtection(of: shown, key: key))
        let kept = try connection(store)
        #expect(kept.isProtectionSealed)
        #expect(kept.stored.hasProtection(of: profile.withStrictProtection))
        #expect(!kept.isAddressSealed)
        #expect(kept.wasSealed(at: profile))
        // The person saw other settings than those that are stored now.
        #expect(try !store.keepStrictProtection(of: shown, key: key))
    }

    /// What a connect finds out about a server is written this way.
    @Test func anAddressIsSealedAgainInTheTransactionThatChangesIt() throws {
        let (store, _) = try makeStore()
        func connect(with mode: String) throws {
            try store.write { db in
                let before = try #require(try ConnectionProfile.fetchOne(db))
                var after = before
                after.tlsMode = mode
                try after.updateChanges(db, from: before)
                try BerryStore.renewAddressSeal(db, from: before, to: after, key: key)
            }
        }
        try connect(with: "require")
        #expect(try connection(store).isAddressSealed)
        #expect(try connection(store).stored.tlsMode == "require")

        try change(store, "host = 'other.example'")
        try connect(with: "prefer")
        #expect(try !connection(store).isAddressSealed)
        try change(store, "host = 'db.example', tlsMode = 'require'")
        #expect(try connection(store).isAddressSealed)
    }

    @Test func theOrderOfTheListLeavesTheSealsAlone() throws {
        let (store, profile) = try makeStore()
        let second = ConnectionProfile(driverID: "mysql", name: "Second", sortOrder: 1)
        try store.save(second, key: key)
        try store.executeForTesting("UPDATE connection_profile SET host = 'other.example' WHERE id = ?", arguments: [profile.id])
        try store.setConnectionOrder([second.id, profile.id])
        let list = try store.sealedConnections(key: key)
        #expect(list.map(\.stored.id) == [second.id, profile.id])
        #expect(list.map(\.isAddressSealed) == [true, false])
        #expect(list.map(\.isProtectionSealed) == [true, true])
    }

    @Test func aConnectionPutBackHasTheSealsItHad() throws {
        let (store, profile) = try makeStore()
        try change(store, "host = 'other.example'")
        let changed = try connection(store)
        try store.save(changed.stored, key: key)
        #expect(try connection(store).isAddressSealed)
        try store.restore(changed)
        #expect(try !connection(store).isAddressSealed)
        #expect(try connection(store).isProtectionSealed)

        try store.deleteProfile(id: profile.id)
        try store.restore(changed)
        #expect(try store.allProfiles().isEmpty)
    }

    @Test func aCopyIsSealedAsFarAsItsOriginal() throws {
        let (store, profile) = try makeStore()
        var copy = profile
        copy.id = UUID()
        try store.save(copy, sealingAddress: false, key: key)
        let saved = try #require(try store.sealedConnection(id: copy.id, key: key))
        #expect(!saved.isAddressSealed)
        #expect(!saved.wasChanged)
        #expect(saved.isProtectionSealed)
    }

    /// A linked connection stores a placeholder for its SSH host.
    @Test func aLinkedConnectionIsSealed() throws {
        let store = try BerryStore(path: ":memory:")
        let linked = ConnectionProfile(
            driverID: "postgres", name: "prod", host: "localhost", sshEnabled: true, sshConfigHost: "prod-bastion")
        try store.save(linked, key: key)
        #expect(try connection(store).isAddressSealed)
        #expect(try connection(store).wasSealed(at: linked))
    }

    /// A save without the key leaves the seals as they are.
    @Test func whatIsSavedWithoutAKeyIsNotSealed() throws {
        let (store, profile) = try makeStore()
        var edited = profile
        edited.host = "other.example"
        try store.save(edited)
        #expect(try !connection(store).isAddressSealed)
        #expect(try store.sealedConnections(key: nil).map(\.isAddressSealed) == [true])
    }

    // MARK: The first start, and the assistant

    @Test func theFirstStartSealsWhatIsThere() throws {
        let store = try BerryStore(path: ":memory:")
        let profile = ConnectionProfile(driverID: "postgres", name: "Shop", host: "db.example")
        try store.save(profile)
        try store.saveAISetting(setting(profile.id))
        #expect(try !connection(store).isAddressSealed)

        try store.sealAllConnections(key: key) { _ in true }
        #expect(try connection(store).isAddressSealed)
        #expect(try connection(store).isProtectionSealed)
        #expect(try store.aiSetting(profileID: profile.id, key: key, mayRunOnProduction: true)?.aiEnabled == true)
    }

    private func setting(_ id: UUID) -> AIConnectionSetting {
        AIConnectionSetting(
            profileID: id, aiEnabled: true, allowSampleRows: false, autoApproveSelects: false, consentGiven: true)
    }

    @Test(arguments: [
        "aiEnabled = 0", "allowSampleRows = 1", "autoApproveSelects = 1", "consentGiven = 0",
        "enabledMcpServers = '[\"x\"]'", "trustedMcpServers = '[\"x\"]'", "seal = NULL",
    ])
    func assistantSettingsWrittenByAnythingElseAreOff(assignment: String) throws {
        let (store, profile) = try makeStore()
        try store.saveAISetting(setting(profile.id), key: key, mayRunOnProduction: false)
        func stored() throws -> AIConnectionSetting? {
            try store.aiSetting(profileID: profile.id, key: key, mayRunOnProduction: false)
        }
        #expect(try stored()?.aiEnabled == true)

        try store.executeForTesting("UPDATE ai_connection_setting SET \(assignment)")
        let strict = try #require(try stored())
        #expect(!strict.aiEnabled)
        #expect(!strict.allowSampleRows)
        #expect(!strict.autoApproveSelects)
        #expect(!strict.consentGiven)
        #expect(strict.enabledMcpServers == "[]")
        #expect(strict.trustedMcpServers == "[]")
    }

    /// The choice is kept beside the store.
    @Test func theChoiceToRunOnProductionIsCovered() throws {
        let (store, profile) = try makeStore()
        #expect(try store.aiSetting(profileID: profile.id, key: key, mayRunOnProduction: false) == nil)
        try store.saveAISetting(setting(profile.id), key: key, mayRunOnProduction: false)
        #expect(try store.aiSetting(profileID: profile.id, key: key, mayRunOnProduction: true)?.aiEnabled == false)
    }
}
