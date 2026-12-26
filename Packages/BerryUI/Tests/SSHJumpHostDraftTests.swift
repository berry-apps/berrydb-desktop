import BerryStore
import Foundation
import Testing

@testable import BerryUI

@Suite("SSH jump host draft")
struct SSHJumpHostDraftTests {
    private func draft(
        host: String = "edge.example", port: String = "", username: String = "hop", password: String = "",
        keyPath: String = "", passphrase: String = "", existing: SSHJumpHostProfile? = nil,
        hasStoredPassword: Bool = false
    ) -> SSHJumpHostDraft {
        var draft = existing.map { SSHJumpHostDraft(editing: $0, hasStoredPassword: hasStoredPassword) }
            ?? SSHJumpHostDraft()
        draft.host = host
        draft.port = port
        draft.username = username
        draft.password = password
        draft.keyPath = keyPath
        draft.passphrase = passphrase
        return draft
    }

    @Test func aCompleteDraftBecomesAJumpHostWithItsTypedSecrets() throws {
        let made = draft(host: " edge.example ", port: "2222", username: " hop ", password: "secret")
        #expect(made.problem == nil)
        let host = made.jumpHost
        #expect(host.host == "edge.example" && host.port == 2222 && host.username == "hop")
        #expect(host.keyPath == nil)
        #expect(made.typedSecret == SSHJumpHostSecret(password: "secret"))
    }

    @Test func anEmptyPortIsTheSSHDefault() {
        #expect(draft(password: "p").jumpHost.port == 22)
    }

    @Test(arguments: [
        ("", "hop", "", "Enter the jump host's address."),
        ("edge example", "hop", "", "The jump host's address cannot contain spaces."),
        ("edge", "", "", "Enter the user name for the jump host."),
        ("edge", "h op", "", "The user name cannot contain spaces."),
        ("edge", "hop", "0", "The port must be a number from 1 to 65535."),
        ("edge", "hop", "70000", "The port must be a number from 1 to 65535."),
        ("edge", "hop", "22a", "The port must be a number from 1 to 65535."),
    ])
    func anIncompleteDraftSaysWhatIsMissing(host: String, username: String, port: String, problem: String) {
        #expect(draft(host: host, port: port, username: username, password: "p").problem
            == L(String.LocalizationValue(problem)))
    }

    /// Where the secrets are asked for at each connection, none is needed
    /// here and one that was typed before is not kept.
    @Test func aConnectionThatAsksNeedsNoSecretOfTheJumpHost() {
        var asking = draft()
        asking.asksForSecrets = true
        #expect(asking.problem == nil)
        asking.password = "typed"
        asking.keyPath = "/keys/edge"
        asking.passphrase = "typed"
        #expect(asking.typedSecret == SSHJumpHostSecret())
    }

    /// A new jump host needs a way to sign in; an edited one keeps the
    /// password stored for it when the field is left empty.
    @Test func aNewJumpHostNeedsAPasswordOrAKey() {
        #expect(draft().problem == L("Enter a password or choose a private key."))
        #expect(draft(keyPath: "/keys/id_ed25519").problem == nil)
        let existing = SSHJumpHostProfile(host: "edge.example", username: "hop")
        #expect(draft(existing: existing, hasStoredPassword: true).problem == nil)
        let moved = draft(host: "other.example", existing: existing, hasStoredPassword: true)
        #expect(moved.problem == L("Enter a password or choose a private key."))
        #expect(draft(existing: existing, hasStoredPassword: true).typedSecret == SSHJumpHostSecret())
    }

    /// A host that signed in with a key has no password stored, so
    /// clearing its key without typing one leaves it no way to sign in.
    @Test func anEditedHostWithoutAStoredPasswordNeedsOneWhenItsKeyIsCleared() {
        let keyed = SSHJumpHostProfile(host: "edge.example", username: "hop", keyPath: "/keys/a")
        #expect(draft(keyPath: "/keys/a", existing: keyed).problem == nil)
        #expect(draft(existing: keyed).problem == L("Enter a password or choose a private key."))
        #expect(draft(password: "p", existing: keyed).problem == nil)
    }

    @Test func editingKeepsTheHostsIDAndBookmarkWhileThePathIsUnchanged() {
        let existing = SSHJumpHostProfile(
            host: "edge.example", port: 2200, username: "hop", keyPath: "/keys/a", keyBookmark: Data([1]))
        let editing = SSHJumpHostDraft(editing: existing, hasStoredPassword: false)
        #expect(editing.host == "edge.example" && editing.port == "2200" && editing.keyPath == "/keys/a")
        #expect(editing.jumpHost == existing)

        var moved = editing
        moved.keyPath = "/keys/b"
        #expect(moved.jumpHost.id == existing.id)
        #expect(moved.jumpHost.keyBookmark == nil)

        moved.pickedBookmark = (path: "/keys/b", bookmark: Data([2]))
        #expect(moved.jumpHost.keyBookmark == Data([2]))
    }

    @Test func aPassphraseIsKeptOnlyWithAKey() {
        let withKey = draft(keyPath: "/keys/a", passphrase: "phrase")
        #expect(withKey.typedSecret == SSHJumpHostSecret(keyPassphrase: "phrase"))
        let withoutKey = draft(password: "p", passphrase: "phrase")
        #expect(withoutKey.typedSecret == SSHJumpHostSecret(password: "p"))
    }

    @Test func aRowSummarisesTheHostAndHowItSignsIn() {
        let keyed = SSHJumpHostProfile(host: "edge.example", port: 2200, username: "hop", keyPath: "/keys/id_ed25519")
        #expect(SSHJumpHostDraft.address(of: keyed) == "hop@edge.example:2200")
        let plain = SSHJumpHostProfile(host: "edge.example", username: "hop")
        #expect(SSHJumpHostDraft.address(of: plain) == "hop@edge.example:22")
    }

    @Test func theJumpHostStringsHaveAVietnameseEntry() throws {
        let path = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        for key in [
            "Jump Hosts", "Add Jump Host…", "Jump host %lld: %@, %@", "Move jump host %lld up",
            "Move jump host %lld down", "Edit jump host %lld", "Remove jump host %lld", "New Jump Host",
            "Edit Jump Host", "Enter a password or choose a private key.", "The port must be a number from 1 to 65535.",
            "The tunnel connects to each jump host in order, then to the SSH host.",
        ] {
            let missing = "\u{0}missing"
            #expect(bundle.localizedString(forKey: key, value: missing, table: nil) != missing, "no entry for \(key)")
        }
    }
}
