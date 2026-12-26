import BerryDriverKit
import Darwin
import Foundation
import NIOConcurrencyHelpers
import Testing

@testable import BerryTunnel

/// An ssh-agent of the test on a socket of its own, so no test asks the
/// agent of whoever runs it. `answer` gets each request and returns the
/// reply, or nil to say nothing for as long as the client stays.
final class FakeSSHAgent: @unchecked Sendable {
    let folder = "/tmp/bua-\(UUID().uuidString.prefix(8))"
    var path: String { folder + "/agent" }
    var agent: SSHUserAgent { SSHUserAgent(socketPath: path) }
    var requests: [[UInt8]] { seen.withLockedValue { $0 } }

    private let seen = NIOLockedValueBox<[[UInt8]]>([])
    private let isClosed = NIOLockedValueBox(false)
    private let ended = DispatchSemaphore(value: 0)

    init(answer: @escaping @Sendable ([UInt8]) -> [UInt8]?) throws {
        try #require(mkdir(folder, 0o700) == 0)
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(listener >= 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let name = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: name) }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0)
        try #require(listen(listener, 8) == 0)
        let thread = Thread { [seen, isClosed, ended] in
            while !isClosed.withLockedValue({ $0 }) {
                guard Self.isReadable(listener) else { continue }
                let client = accept(listener, nil, nil)
                guard client >= 0 else { continue }
                Self.serve(client, seen: seen, isClosed: isClosed, answer: answer)
                close(client)
            }
            close(listener)
            ended.signal()
        }
        thread.start()
    }

    private static func isReadable(_ descriptor: Int32) -> Bool {
        var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        return poll(&event, 1, 50) > 0
    }

    private static func serve(
        _ client: Int32, seen: NIOLockedValueBox<[[UInt8]]>, isClosed: NIOLockedValueBox<Bool>,
        answer: @Sendable ([UInt8]) -> [UInt8]?
    ) {
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var frames = SSHAgentFrames()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !isClosed.withLockedValue({ $0 }) {
            guard isReadable(client) else { continue }
            let count = read(client, &buffer, buffer.count)
            guard count > 0 else { return }
            frames.append(Array(buffer[0..<count]))
            while let message = try? frames.next() {
                seen.withLockedValue { $0.append(message) }
                guard let reply = answer(message) else { continue }
                let frame = SSHAgentFrames.frame(reply)
                _ = frame.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
            }
        }
    }

    deinit {
        isClosed.withLockedValue { $0 = true }
        _ = ended.wait(timeout: .now() + 5)
        try? FileManager.default.removeItem(atPath: folder)
    }

    static func identities(_ keys: [(blob: [UInt8], comment: String)]) -> [UInt8] {
        var reply = [SSHAgentMessage.identitiesAnswer] + SSHWire.uint32(keys.count)
        for key in keys { reply += SSHWire.string(key.blob) + SSHWire.string(Array(key.comment.utf8)) }
        return reply
    }

    /// Holds `keys` and signs with them. `flags` replaces those of a
    /// request, as an agent that does not know them would.
    static func holding(_ keys: [SSHPrivateKey], flags override: UInt32? = nil) throws -> FakeSSHAgent {
        try FakeSSHAgent { message in
            var reader = AgentReader(message)
            switch reader.byte() {
            case SSHAgentMessage.requestIdentities:
                return identities(keys.enumerated().map { ($1.publicKeyBlob, "key \($0)") })
            case SSHAgentMessage.signRequest:
                guard let blob = reader.string(), let data = reader.string(), let flags = reader.uint32(),
                      let key = keys.first(where: { $0.publicKeyBlob == blob }),
                      let signature = try? SSHAgentSigner.signature(of: data, with: key, flags: override ?? flags)
                else { return [SSHAgentMessage.failure] }
                return [SSHAgentMessage.signResponse] + SSHWire.string(signature)
            default:
                return [SSHAgentMessage.failure]
            }
        }
    }

    static func fixture(_ type: String) throws -> SSHPrivateKey {
        guard case .decoded(let key) = try SSHPrivateKey.prepare(
            fileContents: try OpenSSHKeyFixtures.unencrypted(type), passphrase: nil)
        else { throw SSHKeyError.malformed }
        return key
    }

    /// The key at `index` of this agent, to sign in with.
    func identity(_ index: Int = 0, progress: (@Sendable (SSHTunnelProgress) -> Void)? = nil) throws -> SSHIdentity {
        let key = SSHAgentKey(agent: agent, key: try agent.keys()[index], progress: progress, patience: .zero)
        return SSHIdentity(signer: .agent(key))
    }
}

@Suite("The person's SSH agent")
struct SSHUserAgentTests {
    @Test func theKeysAreListedWithTheirNameTypeAndFingerprint() throws {
        let ed25519 = try FakeSSHAgent.fixture("ed25519").publicKeyBlob
        let rsa = try FakeSSHAgent.fixture("rsa").publicKeyBlob
        let security = SSHWire.string(Array("sk-ssh-ed25519@openssh.com".utf8)) + SSHWire.string(Array(repeating: 1, count: 32))
        let fake = try FakeSSHAgent { _ in
            FakeSSHAgent.identities([(ed25519, "me@mac"), (rsa, "a\u{202E}b\n"), (security, "touch")])
        }

        #expect(fake.agent.isReachable())
        let keys = try fake.agent.keys()

        #expect(keys.map(\.typeName) == ["ED25519", "RSA", "sk-ssh-ed25519@openssh.com"])
        #expect(keys.map(\.isUsable) == [true, true, false])
        #expect(keys.first?.fingerprint == SSHHostPublicKey(wireBlob: Data(ed25519))?.fingerprint)
        // A name cannot reorder or hide the text around it.
        #expect(keys.map(\.comment) == ["me@mac", "a\\u{202E}b\\n", "touch"])
        #expect(fake.requests == [[SSHAgentMessage.requestIdentities]])
    }

    private func problem(_ fingerprint: String, socket: String) async -> String {
        do {
            _ = try await SSHAgentKey.find(fingerprint, socket: socket, progress: nil)
            return ""
        } catch {
            return error.localizedDescription
        }
    }

    /// No agent, an agent without keys and an agent without the chosen key
    /// are three different things to the person.
    @Test func whatIsWrongWithTheAgentIsTold() async throws {
        let absent = await problem("SHA256:x", socket: "/tmp/berry-no-such-agent")
        #expect(absent.contains("cannot reach the SSH agent at /tmp/berry-no-such-agent"))

        let empty = try FakeSSHAgent.holding([])
        let withoutKeys = await problem("SHA256:chosen", socket: empty.path)
        #expect(withoutKeys.contains("empty or locked") && withoutKeys.contains("SHA256:chosen"))

        let other = try FakeSSHAgent.holding([try FakeSSHAgent.fixture("ed25519")])
        #expect(await problem("SHA256:chosen", socket: other.path).contains("SHA256:chosen"))

        let garbage = try FakeSSHAgent { _ in [SSHAgentMessage.identitiesAnswer, 0, 0, 0, 9] }
        #expect(await problem("SHA256:x", socket: garbage.path).contains("not valid"))
    }

    @Test func aPathTooLongForASocketIsUnreachable() {
        #expect(!SSHUserAgent(socketPath: "/tmp/" + String(repeating: "a", count: 200)).isReachable())
    }

    @Test func theAgentOfTheLoginComesFromTheEnvironment() {
        #expect(SSHUserAgent.standard(variables: ["SSH_AUTH_SOCK": "/tmp/a"]) == SSHUserAgent(socketPath: "/tmp/a"))
        #expect(SSHUserAgent.standard(variables: ["SSH_AUTH_SOCK": ""]) == nil)
        #expect(SSHUserAgent.standard(variables: [:]) == nil)
    }

    /// The wait for a person is reported, and ends as soon as nobody waits
    /// for the signature.
    @Test func aWaitIsReportedAndCanBeEnded() throws {
        let key = try FakeSSHAgent.fixture("ed25519")
        let fake = try FakeSSHAgent { message in
            message.first == SSHAgentMessage.requestIdentities
                ? FakeSSHAgent.identities([(key.publicKeyBlob, "slow")]) : nil
        }
        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        let (interrupt, stop) = (ends[0], ends[1])
        defer { for end in [interrupt, stop] { close(end) } }
        let heard = NIOLockedValueBox<[SSHTunnelProgress]>([])
        let identity = try fake.identity { event in
            heard.withLockedValue { $0.append(event) }
            var byte: UInt8 = 0
            if event == .waitingForAgent { _ = Darwin.write(stop, &byte, 1) }
        }
        guard case .agent(let slow) = identity.signer else {
            Issue.record("not a key of the agent")
            return
        }
        #expect(throws: SSHUserAgent.Problem.interrupted) {
            try slow.signature(of: [1, 2, 3], flags: 0, algorithm: "ssh-ed25519", interrupt: interrupt)
        }
        #expect(heard.withLockedValue { $0 } == [.waitingForAgent, .waitingForAgentEnded])
    }

    /// A try that nobody asked for waits for no agent that may be asking the
    /// person, and does not even begin where the agent asked them before.
    @Test func aTryNobodyAskedForLeavesThePersonAlone() throws {
        let key = try FakeSSHAgent.fixture("ed25519")
        let fake = try FakeSSHAgent { message in
            message.first == SSHAgentMessage.requestIdentities
                ? FakeSSHAgent.identities([(key.publicKeyBlob, "asks")]) : nil
        }
        let hop = SSHHop(
            host: "bastion", port: 22, username: "ops", credential: .identity(try fake.identity()),
            knownHosts: makeIsolatedKnownHosts())
        guard case .agent(var asking)? = hop.leavingThePersonAlone().credential.systemIdentity?.signer else {
            Issue.record("not a key of the agent")
            return
        }
        #expect(asking.limit == SSHAgentKey.limitWithoutThePerson)
        asking.limit = .milliseconds(1)
        #expect(throws: SSHUserAgent.Problem.noAnswer) {
            try asking.signature(of: [1, 2, 3], flags: 0, algorithm: "ssh-ed25519", interrupt: -1)
        }

        let withAgent = SSHConfig(host: "bastion", username: "ops", agentKey: "SHA256:key")
        let withKeyFile = SSHConfig(host: "bastion", username: "ops", privateKeyPath: "/keys/me")
        let automatic = SSHSignInRequest(isAutomatic: true)
        let asked = SSHAgentQuestions.Asked([])
        let questions = SSHAgentQuestions(asked: asked)
        try questions.begin(automatic, for: withAgent)
        let heard = NIOLockedValueBox<[SSHTunnelProgress]>([])
        let hear = questions.hearing({ step in heard.withLockedValue { $0.append(step) } }, for: withAgent)
        hear(.waitingForAgent)
        #expect(heard.withLockedValue { $0 } == [.waitingForAgent])
        #expect(throws: DriverError.self) { try questions.begin(automatic, for: withAgent) }
        try questions.begin(automatic, for: withKeyFile)

        // Each read of a coding agent opens a tunnel anew. It does not make
        // the agent ask again, also where only a jump host uses the key.
        let nextRead = SSHAgentQuestions(asked: asked)
        let throughJump = SSHConfig(
            host: "db", username: "ops", privateKeyPath: "/keys/me",
            jumpHosts: [SSHJumpHost(host: "bastion", username: "ops", agentKey: "SHA256:key")])
        for ssh in [withAgent, throughJump] {
            #expect(throws: DriverError.self) { try nextRead.begin(automatic, for: ssh) }
        }
        let withOtherKey = SSHConfig(host: "bastion", username: "ops", agentKey: "SHA256:other")
        try nextRead.begin(automatic, for: withOtherKey)

        // Forgotten when the person signs in without being asked.
        try questions.begin(SSHSignInRequest(), for: withAgent)
        try nextRead.begin(automatic, for: withAgent)
    }

    /// Two connections share an SSH connection only when they sign in with
    /// the same key of the same agent.
    @Test func theKeyIsPartOfWhatConnectionsShare() {
        let store = KnownHostsStore(fileURL: URL(fileURLWithPath: "/tmp/berry-no-such-store"))
        func key(_ agentKey: String?, _ socket: String? = nil) -> SSHRouteRegistry.Key {
            SSHRouteRegistry.Key(
                SSHConfig(host: "10.0.0.7", username: "ops", agentKey: agentKey, agentSocket: socket), knownHosts: store)
        }
        #expect(key("SHA256:a") == key("SHA256:a"))
        #expect(key("SHA256:a") != key("SHA256:b"))
        #expect(key("SHA256:a") != key("SHA256:a", "/tmp/other"))
        #expect(key("SHA256:a") != key(nil))
    }

    /// Only the system ssh can sign in with a key it does not hold.
    @Test func aRouteWithAnAgentKeyRunsOnTheSystemSSH() throws {
        let fake = try FakeSSHAgent.holding([try FakeSSHAgent.fixture("ed25519")])
        let hop = SSHHop(
            host: "10.0.0.7", port: 22, username: "ops", credential: .identity(try fake.identity()),
            knownHosts: makeIsolatedKnownHosts())
        let target = SSHForwardTarget(host: "db", port: 1)
        let supervisor = URL(fileURLWithPath: "/usr/bin/true")
        #expect(SSHTransportPolicy.engine(for: hop, target: target, supervisor: supervisor) is SystemSSHEngine)
        #expect(throws: DriverError.self) { try NIOSSHEngine.offer(for: hop.credential) }
    }
}

@Suite("Keys of an agent in the SSH config file")
struct SSHConfigAgentTests {
    /// ssh signs with the agent's key where the file names the public half
    /// of one, or a key whose private half is not there.
    @Test func aPublicKeyFileStandsForAKeyOfTheAgent() throws {
        let fixture = try SSHConfigFixture(
            """
            Host public
                IdentityFile ~/.ssh/work.pub
                IdentityAgent ~/.ssh/agent.sock
            Host half
                IdentityFile ~/.ssh/work
                IdentityAgent $BERRY_AGENT
            Host none
                IdentityFile ~/.ssh/work.pub
                IdentityAgent none
            """)
        defer { fixture.remove() }
        let blob = try FakeSSHAgent.fixture("ed25519").publicKeyBlob
        try fixture.write("ssh-ed25519 \(Data(blob).base64EncodedString()) me@mac\n", to: "work.pub")
        let fingerprint = try #require(SSHHostPublicKey(wireBlob: Data(blob))).fingerprint
        let files = fixture.files(variables: ["BERRY_AGENT": "/tmp/berry-agent"])

        let named = try files.route(to: "public").server
        #expect(named.agentKey == fingerprint)
        #expect(named.keyPath == nil)
        #expect(named.agentSocket == fixture.folder.appendingPathComponent("agent.sock").path)
        let half = try files.route(to: "half").server
        #expect(half.agentKey == fingerprint)
        #expect(half.agentSocket == "/tmp/berry-agent")
        #expect(fixture.problem("none").contains("IdentityAgent none"))

        let linked = try files.resolved(SSHConfig(host: "", port: 0, username: "", configHost: "half"))
        #expect(linked.agentKey == fingerprint)
        #expect(linked.agentSocket == "/tmp/berry-agent")
        // A private key file that is there signs itself.
        try fixture.write("key", to: "work")
        #expect(try files.route(to: "half").server.agentKey == nil)
        // A key chosen for the connection counts in place of the file's.
        let typed = try files.resolved(
            SSHConfig(host: "", port: 0, username: "", configHost: "public", agentKey: "SHA256:own"))
        #expect(typed.agentKey == "SHA256:own")
        #expect(typed.privateKeyPath == nil)
    }
}
