import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryTunnel

private let key = TestHostKeys.ed25519Key, other = TestHostKeys.ecdsaKey

/// Runs `/usr/bin/ssh-keygen` and returns what it printed.
private func sshKeygen(_ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
    process.arguments = arguments
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

@Suite("The person's own known_hosts")
struct SSHUserKnownHostsTests {
    private func verdict(_ text: String, host: String = "bastion.example", port: Int = 22) -> SSHUserKnownHosts.Verdict {
        SSHUserKnownHosts(text: text).verdict(
            host: host, port: port, keyType: key.typeName, fingerprint: key.fingerprint)
    }

    @Test(arguments: [
        "bastion.example", "Bastion.Example", "other,bastion.example", "*.example", "bastion.exampl?", "b*n.ex*e",
        "*.example,!other.example",
    ])
    func aNameThatCoversTheServerIsTrusted(names: String) {
        #expect(verdict("# comment\n\n\(names) \(key.openSSHString) a comment\n") == .trusted)
    }

    @Test(arguments: [
        "bastion", "bastion.example.org", "*.example,!bastion.example", "!bastion.example", "[bastion.example]:2222", "?",
        "",
    ])
    func aNameThatDoesNotIsUnknown(names: String) {
        #expect(verdict("\(names) \(key.openSSHString)\n") == .unknown)
    }

    @Test func aPortOtherThan22HasALineOfItsOwn() {
        #expect(verdict("[bastion.example]:2222 \(key.openSSHString)", port: 2222) == .trusted)
        #expect(verdict("bastion.example \(key.openSSHString)", port: 2222) == .unknown)
        #expect(verdict("[fe80::1]:2222 \(key.openSSHString)", host: "fe80::1", port: 2222) == .trusted)
    }

    @Test func anotherKeyOfTheSameTypeIsAChange() {
        let blob = Data(SSHWire.string(Array("ssh-ed25519".utf8)) + SSHWire.string([UInt8](repeating: 7, count: 32)))
        let changed = SSHHostPublicKey(wireBlob: blob)!
        #expect(verdict("bastion.example \(changed.openSSHString)") == .changed(stored: changed.fingerprint))
        #expect(verdict("bastion.example \(changed.openSSHString)\nbastion.example \(key.openSSHString)") == .trusted)
        let both = "bastion.example \(other.openSSHString)\nbastion.example \(changed.openSSHString)"
        #expect(verdict(both) == .changed(stored: changed.fingerprint))
    }

    @Test func onlyAKeyOfAnotherTypeIsNamed() {
        #expect(verdict("bastion.example \(other.openSSHString)")
            == .otherType(listed: "\(other.typeName) \(other.fingerprint)"))
    }

    @Test func aRevokedKeyIsRevokedWhateverElseTheFileSays() {
        let good = "bastion.example \(key.openSSHString)\n"
        #expect(verdict(good + "@revoked bastion.example \(key.openSSHString)") == .revoked)
        #expect(verdict("@revoked * \(key.openSSHString)\n" + good) == .revoked)
        #expect(verdict("@revoked bastion.example \(key.openSSHString)", port: 2222) == .revoked)
        #expect(verdict(good + "@revoked bastion.example \(other.openSSHString)") == .trusted)
        #expect(verdict(good + "@revoked other.example \(key.openSSHString)") == .trusted)
    }

    @Test(arguments: [
        "@cert-authority *", "@unknown bastion.example", "#bastion.example", "bastion.example ssh-rsa",
    ])
    func aLineThatNamesNoHostKeyIsSkipped(start: String) {
        #expect(verdict("\(start) \(key.openSSHString)") == .unknown)
        #expect(SSHUserKnownHosts(text: "bastion.example\nbastion.example ssh-ed25519\nx ssh-ed25519 !!!").count == 0)
    }

    /// Against the names that ssh-keygen itself hashes.
    @Test func hashedNamesAreMatched() throws {
        let file = NSTemporaryDirectory() + "berry-hashed-\(UUID().uuidString)"
        defer { for path in [file, file + ".old"] { try? FileManager.default.removeItem(atPath: path) } }
        try "bastion.example \(key.openSSHString)\n[bastion.example]:2222 \(other.openSSHString)\n"
            .write(toFile: file, atomically: true, encoding: .utf8)
        _ = try sshKeygen(["-H", "-f", file])
        let text = try String(contentsOfFile: file, encoding: .utf8)
        try #require(text.hasPrefix("|1|") && !text.contains("bastion"))
        #expect(verdict(text) == .trusted)
        #expect(verdict(text, host: "Bastion.example") == .trusted)
        let listed = "\(other.typeName) \(other.fingerprint)"
        #expect(verdict(text, port: 2222) == .otherType(listed: listed))
        #expect(verdict(text, port: 2223) == .unknown)
        #expect(verdict(text, host: "other.example") == .unknown)
        #expect(verdict("|1|x|y \(key.openSSHString)") == .unknown)
        #expect(verdict("@revoked " + text) == .revoked)
    }

    /// The fingerprint and the type a person compares.
    @Test func aKeyIsNamedAsSSHKeygenNamesIt() throws {
        for key in [key, other] {
            let file = NSTemporaryDirectory() + "berry-key-\(UUID().uuidString)"
            defer { try? FileManager.default.removeItem(atPath: file) }
            try (key.openSSHString + "\n").write(toFile: file, atomically: true, encoding: .utf8)
            let printed = try sshKeygen(["-l", "-f", file]).split(whereSeparator: \.isWhitespace).map(String.init)
            #expect(printed.count > 2 && printed[1] == key.fingerprint)
            #expect(printed.last == "(\(key.typeName))")
        }
    }
}

/// What is sent to a server nobody has agreed to yet, through the in-process
/// engine and a server in this process that counts sign-ins.
@Suite("Agreeing to SSH servers", .timeLimit(.minutes(5)))
struct SSHHostKeyAgreementTests {
    private func open(
        _ server: LoopbackSSHServer, store: KnownHostsStore, acceptsNew: Bool = false, isAttended: Bool = true
    ) async throws -> SSHTunnel {
        try await SSHTunnel.open(
            SSHConfig(
                host: "127.0.0.1", port: server.port, username: LoopbackSSHServer.username,
                password: LoopbackSSHServer.password, acceptsNewHostKeys: acceptsNew),
            targetHost: "db.internal", targetPort: 5432, knownHosts: store, isAttended: isAttended)
    }

    private func hostKey(of server: LoopbackSSHServer) throws -> SSHHostPublicKey {
        try #require(SSHHostPublicKey(server.hostKey.publicKey))
    }

    private func store(_ userFile: String) -> KnownHostsStore {
        KnownHostsStore(fileURL: URL(fileURLWithPath: makeIsolatedKnownHosts().path)) { SSHUserKnownHosts(text: userFile) }
    }

    /// Whoever sits between the Mac and a new server learns nothing: no
    /// user name, password or signature is sent before the person agrees.
    @Test func aNewServerGetsNoSignInUntilThePersonAgrees() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let store = makeIsolatedKnownHosts()
        let expected = try hostKey(of: server).fingerprint
        do {
            try await open(server, store: store).close()
            Issue.record("signed in to a server nobody agreed to")
        } catch let DriverError.sshHostKeyUnknown(host, port, keyType, fingerprint, listed) {
            #expect(host == "127.0.0.1" && port == server.port && keyType == "ED25519" && fingerprint == expected)
            #expect(listed == nil)
        }
        #expect(server.signInRequests == 0)
        #expect(store.trustedServers().isEmpty)

        store.trust(host: "127.0.0.1", port: server.port, fingerprint: expected)
        let tunnel = try await open(server, store: store)
        #expect(server.signInRequests > 0)
        await tunnel.close()
    }

    @Test func aConnectionThatAcceptsNewServersAsksNothingAndPinsTheKey() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let store = makeIsolatedKnownHosts()
        try await open(server, store: store, acceptsNew: true).close()
        let presented = try hostKey(of: server).fingerprint
        #expect(store.trustedServers().map(\.fingerprint) == [presented])
    }

    /// The setting is about new keys only.
    @Test func aConnectionThatAcceptsNewServersRefusesAChangedKey() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let store = makeIsolatedKnownHosts()
        store.trust(host: "127.0.0.1", port: server.port, fingerprint: other.fingerprint)
        await #expect { try await open(server, store: store, acceptsNew: true) } throws: { error in
            guard case DriverError.sshHostKeyChanged = error else { return false }
            return true
        }
        #expect(server.signInRequests == 0)
        #expect(store.storedFingerprint(host: "127.0.0.1", port: server.port) == other.fingerprint)
    }

    @Test func workWithoutAWindowNeverAcceptsANewServer() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let store = makeIsolatedKnownHosts()
        await #expect { try await open(server, store: store, acceptsNew: true, isAttended: false) } throws: { error in
            guard case DriverError.sshHostKeyUnknown = error else { return false }
            return error.localizedDescription.contains("BerryDB window")
        }
        #expect(server.signInRequests == 0)
        #expect(store.trustedServers().isEmpty)
    }

    @Test func aServerListedInThePersonsFileNeedsNoQuestion() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let presented = try hostKey(of: server)
        let hosts = store("[127.0.0.1]:\(server.port) \(presented.openSSHString)")
        try await open(server, store: hosts).close()
        #expect(hosts.storedFingerprint(host: "127.0.0.1", port: server.port) == presented.fingerprint)
    }

    @Test func aServerListedWithAnotherKeyIsReportedAsChanged() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let blob = Data(SSHWire.string(Array("ssh-ed25519".utf8)) + SSHWire.string([UInt8](repeating: 7, count: 32)))
        let listed = try #require(SSHHostPublicKey(wireBlob: blob))
        let hosts = store("[127.0.0.1]:\(server.port) \(listed.openSSHString)")
        await #expect { try await open(server, store: hosts, acceptsNew: true) } throws: { error in
            guard case DriverError.sshHostKeyChanged(_, _, let stored, _) = error else { return false }
            return stored == listed.fingerprint
        }
        #expect(server.signInRequests == 0)
        #expect(hosts.trustedServers().isEmpty)
    }

    /// A machine in between can answer with a key of a type the file does not
    /// list. The question names the key that is listed.
    @Test func aServerListedWithAnotherTypeOfKeyIsNeverAcceptedSilently() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let hosts = store("[127.0.0.1]:\(server.port) \(other.openSSHString)")
        await #expect { try await open(server, store: hosts, acceptsNew: true) } throws: { error in
            "\(error)".contains(other.fingerprint)
        }
        #expect(server.signInRequests == 0)
        #expect(hosts.trustedServers().isEmpty)
    }

    /// Two windows can open the same new server at once, and be shown
    /// different keys.
    @Test func acceptingNewServersDoesNotReplaceAKeyPinnedMeanwhile() async throws {
        let hosts = makeIsolatedKnownHosts()
        await #expect {
            _ = try await SSHTunnel.settlingHostKeys(of: [("bastion.example", 22)], in: hosts, acceptsNew: true) {
                if let pin = hosts.storedFingerprint(host: "bastion.example", port: 22) {
                    throw DriverError.sshHostKeyChanged(
                        host: "bastion.example", port: 22, stored: pin, presented: key.fingerprint)
                }
                hosts.trust(host: "bastion.example", port: 22, fingerprint: other.fingerprint)
                throw DriverError.sshHostKeyUnknown(
                    host: "bastion.example", port: 22, keyType: key.typeName, fingerprint: key.fingerprint,
                    listed: nil)
            }
        } throws: { error in
            guard case DriverError.sshHostKeyChanged = error else { return false }
            return true
        }
        #expect(hosts.storedFingerprint(host: "bastion.example", port: 22) == other.fingerprint)
    }

    /// Nobody is there to be asked when a route signs in again by itself, so
    /// it pins no key, not even one that needs no question at other times.
    @Test func aTryThatPinsNothingAsksAboutAServerThatNeedsNoQuestion() async throws {
        let hosts = store("bastion.example \(key.openSSHString)")
        await #expect {
            _ = try await SSHTunnel.settlingHostKeys(
                of: [("bastion.example", 22)], in: hosts, acceptsNew: true, pinsKeys: false
            ) {
                throw DriverError.sshHostKeyUnknown(
                    host: "bastion.example", port: 22, keyType: key.typeName, fingerprint: key.fingerprint,
                    listed: nil)
            }
        } throws: { error in
            guard case DriverError.sshHostKeyUnknown = error else { return false }
            return true
        }
        #expect(hosts.trustedServers().isEmpty)
    }

    /// Also where new servers are trusted without a question: nobody can say
    /// which are new.
    @Test func aListThatCannotBeReadEndsTheConnection() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let store = makeIsolatedKnownHosts()
        let bytes = Data([0xFF, 0xFE, 0x00, 0x80])
        try bytes.write(to: URL(fileURLWithPath: store.path))
        await #expect { try await open(server, store: store, acceptsNew: true) } throws: { error in
            error.localizedDescription.contains(store.path)
        }
        #expect(server.signInRequests == 0)
        #expect(try Data(contentsOf: URL(fileURLWithPath: store.path)) == bytes)
    }

    /// No engine is asked to connect.
    @Test func aHostThatIsNoNameEndsTheConnection() async throws {
        for host in ["bastion.example\nother", "ann@bastion.example"] {
            await #expect {
                _ = try await SSHTunnel.settlingHostKeys(
                    of: [("jump.example", 22), (host, 22)], in: makeIsolatedKnownHosts(), acceptsNew: true
                ) {
                    Issue.record("signed in")
                    throw CancellationError()
                }
            } throws: { error in
                guard case DriverError.connectionFailed(let text) = error else { return false }
                return !text.contains("bastion")
            }
        }
    }

    /// A pin and the setting for new servers do not get past `@revoked`.
    @Test(arguments: [false, true])
    func aRevokedKeyIsRefused(isPinned: Bool) async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let presented = try hostKey(of: server)
        let hosts = store("@revoked * \(presented.openSSHString)")
        if isPinned { hosts.trust(host: "127.0.0.1", port: server.port, fingerprint: presented.fingerprint) }
        await #expect { try await open(server, store: hosts, acceptsNew: true) } throws: { error in
            guard case DriverError.sshHostKeyRevoked(_, _, let fingerprint) = error else { return false }
            return fingerprint == presented.fingerprint
        }
        #expect(server.signInRequests == 0)
    }

    /// An open connection to a server that was taken off the list must not
    /// stand in for the question.
    @Test func aRemovedServerIsAskedAboutWhileAnotherConnectionToItIsOpen() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let store = makeIsolatedKnownHosts()
        store.trust(host: "127.0.0.1", port: server.port, fingerprint: try hostKey(of: server).fingerprint)
        let first = try await open(server, store: store)
        store.remove(host: "127.0.0.1", port: server.port)
        await #expect { try await open(server, store: store) } throws: { error in
            guard case DriverError.sshHostKeyUnknown = error else { return false }
            return true
        }
        #expect(first.isConnected)
        await first.close()
    }

    /// Taking a server off the list is a later word than the setting of a
    /// connection or a line in the person's own file.
    @Test(arguments: [false, true])
    func aRemovedServerIsAskedAboutWhateverElseWouldTrustIt(isListed: Bool) async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let presented = try hostKey(of: server)
        let hosts = isListed ? store("[127.0.0.1]:\(server.port) \(presented.openSSHString)") : makeIsolatedKnownHosts()
        try await open(server, store: hosts, acceptsNew: !isListed).close()
        let signIns = server.signInRequests
        hosts.remove(host: "127.0.0.1", port: server.port)

        // Refusing changes nothing, so it is asked each time.
        for isAttended in [true, true, false] {
            await #expect {
                try await open(server, store: hosts, acceptsNew: !isListed, isAttended: isAttended)
            } throws: { error in
                guard case DriverError.sshHostKeyUnknown(_, _, _, let fingerprint, _) = error else { return false }
                return fingerprint == presented.fingerprint
            }
        }
        #expect(server.signInRequests == signIns)
        #expect(hosts.trustedServers().isEmpty)

        hosts.trust(host: "127.0.0.1", port: server.port, fingerprint: presented.fingerprint)
        try await open(server, store: hosts).close()
        #expect(server.signInRequests > signIns)
    }

    @Test func theAlgorithmsOfTheConnectionAreKnown() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let tunnel = try await open(server, store: makeIsolatedKnownHosts(), acceptsNew: true)
        let algorithms = try #require(tunnel.algorithms.first)
        #expect(tunnel.algorithms.count == 1)
        #expect(algorithms.server == "127.0.0.1:\(server.port)")
        #expect(algorithms.hostKeyType == "ssh-ed25519")
        // The first of the list SwiftNIO SSH offers.
        #expect(algorithms.keyExchange == "ecdh-sha2-nistp384")
        #expect(algorithms.cipher.hasPrefix("aes"))
        await tunnel.close()
        #expect(tunnel.algorithms.isEmpty)
    }
}

@Suite("SSH algorithms")
struct SSHAlgorithmsTests {
    /// Two servers, as OpenSSH 10.6p1 logs them with `logOption`.
    private static let log = """
        debug2: kex.c:kex_choose_conf():979 (bin=/usr/bin/ssh, pid=1): local client KEXINIT proposal
        debug1: kex.c:choose_kex():906 (bin=/usr/bin/ssh, pid=1): kex: algorithm: mlkem768x25519-sha256
        debug1: kex.c:choose_hostkeyalg():926 (bin=/usr/bin/ssh, pid=1): kex: host key algorithm: ssh-ed25519
        debug1: kex.c:kex_choose_conf():1073 (bin=/usr/bin/ssh, pid=1): kex: server->client cipher: aes256-ctr MAC: hmac-sha2-256 compression: none
        debug1: kex.c:kex_choose_conf():1073 (bin=/usr/bin/ssh, pid=1): kex: client->server cipher: chacha20-poly1305@openssh.com MAC: <implicit> compression: none
        a line of the server's banner: kex: algorithm: forged
        debug1: kex.c:choose_kex():906 (bin=/usr/bin/ssh, pid=2): kex: algorithm: curve25519-sha256
        debug1: kex.c:choose_hostkeyalg():926 (bin=/usr/bin/ssh, pid=2): kex: host key algorithm: rsa-sha2-512
        debug1: kex.c:kex_choose_conf():1073 (bin=/usr/bin/ssh, pid=2): kex: client->server cipher: aes128-gcm@openssh.com MAC: <implicit> compression: none

        """

    @Test func theLogOfTheSystemSSHIsReadInTheOrderOfTheRoute() {
        #expect(SSHServerAlgorithms.read(log: Self.log, servers: ["edge:22", "inner:22"]) == [
            SSHServerAlgorithms(
                server: "edge:22", keyExchange: "mlkem768x25519-sha256", cipher: "chacha20-poly1305@openssh.com",
                hostKeyType: "ssh-ed25519"),
            SSHServerAlgorithms(
                server: "inner:22", keyExchange: "curve25519-sha256", cipher: "aes128-gcm@openssh.com",
                hostKeyType: "rsa-sha2-512"),
        ])
        #expect(SSHServerAlgorithms.read(log: Self.log, servers: ["a", "b", "c"]).isEmpty)
        #expect(SSHServerAlgorithms.read(log: "", servers: ["a"]).isEmpty)
    }

    /// ssh ends its lines with a carriage return and a line feed.
    @Test func theReasonAfterTheAddedLinesIsKept() {
        let log = Self.log.replacingOccurrences(of: "\n", with: "\r\n")
        let reason = "ann@bastion: Permission denied (publickey)."
        let kept = SSHServerAlgorithms.withoutLog(log + "\r\n" + reason + "\r\n")
        #expect(kept.contains(reason))
        #expect(!kept.contains("kex.c:"))
        #expect(SSHServerAlgorithms.read(log: log, servers: ["edge:22", "inner:22"]).count == 2)
    }

    @Test func onlyTheAddedLinesAreLeftOutOfWhatSSHSays() {
        let banner = "a line of the server's banner: kex: algorithm: forged"
        // The line break that ends the log stays.
        #expect(SSHServerAlgorithms.withoutLog(Self.log) == banner + "\n")
        #expect(!SSHServerAlgorithms.isLog("debug1: kex_ext_info_client_parse: server-sig-algs=<ssh-ed25519>"))
    }

    private func offer(_ lists: [String]) -> [UInt8] {
        [20] + [UInt8](repeating: 0, count: 16) + lists.flatMap { SSHWire.string(Array($0.utf8)) }
    }

    @Test func theFirstNameOfTheClientThatTheServerHasIsChosen() throws {
        let client = try #require(SSHServerAlgorithms.Offer(payload: offer(["a,b,c", "k1,k2", "x,y"])))
        let server = try #require(SSHServerAlgorithms.Offer(payload: offer(["c,b", "k2", "y,x"])))
        #expect(SSHServerAlgorithms(server: "s", client: client, answer: server)
            == SSHServerAlgorithms(server: "s", keyExchange: "b", cipher: "x", hostKeyType: "k2"))
        let none = try #require(SSHServerAlgorithms.Offer(payload: offer(["z", "k2", "x"])))
        #expect(SSHServerAlgorithms(server: "s", client: client, answer: none) == nil)
    }

    @Test func aPacketThatIsCutShortOrNoOfferIsNone() {
        let whole = offer(["a", "k", "x"])
        for count in 0..<whole.count { #expect(SSHServerAlgorithms.Offer(payload: whole.prefix(count)) == nil) }
        #expect(SSHServerAlgorithms.Offer(payload: [21] + whole.dropFirst()) == nil)
        #expect(SSHServerAlgorithms.Offer(payload: whole.prefix(17) + [0xFF, 0xFF, 0xFF, 0xFF]) == nil)
    }
}
