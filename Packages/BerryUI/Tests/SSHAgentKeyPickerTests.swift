import BerryStore
import Foundation
import Testing

@testable import BerryTunnel
@testable import BerryUI

@Suite("Choosing a key of the SSH agent")
struct SSHAgentKeyPickerTests {
    private func key(_ type: String, _ comment: String) throws -> SSHUserAgent.Key {
        let blob = SSHWire.string(Array(type.utf8)) + SSHWire.string(Array(repeating: 7, count: 32))
        return SSHUserAgent.Key(comment: comment, publicKey: try #require(SSHHostPublicKey(wireBlob: Data(blob))))
    }

    @Test func onlyKeysThatSignInAreOffered() throws {
        let work = try key("ssh-ed25519", "work")
        let touch = try key("sk-ssh-ed25519@openssh.com", "touch")
        let list = SSHAgentKeyList.keys([work, touch])
        #expect(list.offered(with: "").map(\.title) == ["work (ED25519)"])
        #expect(list.note(for: work.fingerprint) == L("Certificates and keys of hardware security keys in the agent are not listed."))
        // The chosen key stays visible when the agent does not hold it.
        #expect(list.offered(with: "SHA256:gone").map(\.fingerprint) == ["SHA256:gone", work.fingerprint])
        #expect(list.note(for: "SHA256:gone") == L("The SSH agent does not hold the chosen key now."))
    }

    @Test func anEmptyAgentAndOneOutOfReachReadDifferently() {
        let empty = SSHAgentKeyList.keys([]).note(for: "")
        let absent = SSHAgentKeyList(asking: SSHUserAgent(socketPath: "/tmp/berry-no-such-agent")).note(for: "")
        #expect(empty != nil)
        #expect(absent != nil)
        #expect(empty != absent)
        #expect(SSHAgentKeyList(asking: nil) != .loading)
    }

    @Test func aJumpHostSignsInWithTheAgentOrWithItsSecrets() {
        var draft = SSHJumpHostDraft()
        draft.host = "edge.example.com"
        draft.username = "ops"
        draft.password = "secret"
        draft.keyPath = "/keys/edge"
        draft.usesAgent = true
        #expect(draft.problem == L("Choose a key of the SSH agent."))
        draft.agentKey = "SHA256:x"
        #expect(draft.problem == nil)
        #expect(draft.jumpHost.agentKey == "SHA256:x")
        #expect(draft.jumpHost.keyPath == nil)
        #expect(draft.typedSecret == SSHJumpHostSecret(password: nil, keyPassphrase: nil))
        draft.usesAgent = false
        #expect(draft.jumpHost.agentKey == nil)
        #expect(draft.jumpHost.keyPath == "/keys/edge")
        #expect(SSHJumpHostDraft(editing: draft.jumpHost, hasStoredPassword: true).usesAgent == false)
    }
}
