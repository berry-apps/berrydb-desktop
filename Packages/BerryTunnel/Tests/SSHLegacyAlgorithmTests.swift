import BerryDriverKit
import Foundation
import Testing

@testable import BerryTunnel

/// Reading the system ssh's report of a server it shares no algorithm
/// with, and choosing the one outdated algorithm that server needs.
@Suite("Outdated SSH algorithms")
struct SSHLegacyAlgorithmTests {
    // The lines below are what OpenSSH 10.6p1 printed at `LogLevel INFO`
    // against an sshd of this Mac restricted to one old algorithm.

    @Test func aKeyExchangeFailureIsRead() throws {
        let failure = try #require(SSHNegotiationFailure(line: """
            Unable to negotiate with 127.0.0.1 port 42911: no matching key exchange method found. \
            Their offer: diffie-hellman-group14-sha1,ext-info-s,kex-strict-s-v00@openssh.com
            """))
        #expect(failure.family == .keyExchange)
        #expect(failure.remoteHost == "127.0.0.1" && failure.remotePort == 42911)
        #expect(failure.offer == ["diffie-hellman-group14-sha1", "ext-info-s", "kex-strict-s-v00@openssh.com"])
    }

    @Test func aHostKeyFailureIsRead() throws {
        let failure = try #require(SSHNegotiationFailure(line:
            "Unable to negotiate with 127.0.0.1 port 42911: no matching host key type found. Their offer: ssh-rsa"))
        #expect(failure.family == .hostKey)
        #expect(failure.offer == ["ssh-rsa"])
    }

    @Test func aCipherFailureIsRead() throws {
        let failure = try #require(SSHNegotiationFailure(line:
            "Unable to negotiate with 127.0.0.1 port 42911: no matching cipher found. Their offer: aes128-cbc,3des-cbc"))
        #expect(failure.family == .cipher)
        #expect(failure.offer == ["aes128-cbc", "3des-cbc"])
    }

    /// The ssh that `ProxyJump` runs reaches its server through a pipe, so
    /// it knows no address for it.
    @Test func aServerBehindAJumpHostIsUnknownToTheMessage() throws {
        let failure = try #require(SSHNegotiationFailure(line: """
            Unable to negotiate with UNKNOWN port 65535: no matching key exchange method found. \
            Their offer: diffie-hellman-group1-sha1
            """))
        #expect(failure.remoteHost == "UNKNOWN" && failure.remotePort == 65535)
        #expect(failure.names(serverAt: 1, port: 22))
        #expect(!failure.names(serverAt: 0, port: 22))
    }

    @Test func theFirstServerIsNamedByItsPort() throws {
        let failure = try #require(SSHNegotiationFailure(line:
            "Unable to negotiate with 10.0.0.5 port 2222: no matching cipher found. Their offer: aes128-cbc"))
        #expect(failure.names(serverAt: 0, port: 2222))
        #expect(!failure.names(serverAt: 0, port: 22))
        #expect(!failure.names(serverAt: 1, port: 2222))
    }

    @Test(arguments: [
        // MACs are not among the families handled.
        "Unable to negotiate with 127.0.0.1 port 22: no matching MAC found. Their offer: hmac-md5",
        "Unable to negotiate with 127.0.0.1 port 22: no matching cipher found. Their offer: ",
        "Unable to negotiate with 127.0.0.1 port x: no matching cipher found. Their offer: aes128-cbc",
        "Unable to negotiate with 127.0.0.1 port 22: no matching cipher found. Their offer: aes128-cbc;rm",
        "Unable to negotiate with 127.0.0.1 port 22: no matching cipher found. Their offer: aes 128",
        "prefix Unable to negotiate with 127.0.0.1 port 22: no matching cipher found. Their offer: aes128-cbc",
        "berry@127.0.0.1: Permission denied (publickey).",
        "",
    ])
    func anythingElseIsNotAFailureToNegotiate(line: String) {
        #expect(SSHNegotiationFailure(line: line) == nil)
    }

    /// Only the last line counts: ssh exits right after printing it, and an
    /// earlier line could be text a server sent.
    @Test func onlyTheLastLineOfTheOutputIsRead() {
        let failure = "Unable to negotiate with UNKNOWN port 65535: no matching cipher found. Their offer: 3des-cbc"
        #expect(SSHNegotiationFailure.last(in: "Warning: Permanently added 'hop0' (RSA).\r\n\(failure)\r\n")?
            .family == .cipher)
        #expect(SSHNegotiationFailure.last(in: "\(failure)\r\nberry@10.0.0.2: Permission denied (publickey).\r\n")
            == nil)
    }

    @Test func theStrongestOfferedAlgorithmTheSshSupportsIsChosen() {
        let support = SSHAlgorithmSupport(lists: [
            .keyExchange: ["diffie-hellman-group1-sha1", "diffie-hellman-group14-sha1", "curve25519-sha256"],
            .hostKey: ["ssh-rsa", "ssh-ed25519"],
            .cipher: ["3des-cbc", "aes128-cbc", "aes256-cbc"],
        ])
        #expect(support.choose(.keyExchange, offer: ["diffie-hellman-group1-sha1", "diffie-hellman-group14-sha1",
                                                     "ext-info-s"]) == "diffie-hellman-group14-sha1")
        #expect(support.choose(.hostKey, offer: ["ssh-rsa"]) == "ssh-rsa")
        #expect(support.choose(.cipher, offer: ["3des-cbc", "aes128-cbc"]) == "aes128-cbc")
        #expect(support.choose(.cipher, offer: ["3des-cbc"]) == "3des-cbc")
    }

    /// DSA host keys were removed from OpenSSH 10.0, and an algorithm this
    /// ssh does not list is never written to its configuration.
    @Test func anAlgorithmTheSshDoesNotListOrDSAIsNeverChosen() {
        let support = SSHAlgorithmSupport(lists: [
            .keyExchange: ["curve25519-sha256"], .hostKey: ["ssh-ed25519", "ssh-dss"], .cipher: ["aes128-ctr"],
        ])
        #expect(support.choose(.hostKey, offer: ["ssh-dss"]) == nil)
        #expect(support.choose(.keyExchange, offer: ["diffie-hellman-group1-sha1"]) == nil)
        #expect(support.choose(.cipher, offer: ["arcfour", "blowfish-cbc"]) == nil)
    }

    /// The installed ssh, queried with `ssh -Q`.
    @Test func theInstalledSshIsAskedWhatItSupports() {
        let support = SSHAlgorithmSupport.query()
        #expect(support.lists[.keyExchange]?.contains("curve25519-sha256") == true)
        #expect(support.lists[.hostKey]?.contains("ssh-ed25519") == true)
        #expect(support.lists[.cipher]?.contains("aes128-ctr") == true)
        // OpenSSH 10.6p1 still has these, though not by default.
        #expect(support.supports("diffie-hellman-group14-sha1"))
        #expect(support.supports("ssh-rsa"))
        #expect(support.supports("aes128-cbc"))
        #expect(support.supports(SSHLegacyAlgorithm.rsaSHA1SignIn))
        #expect(!support.supports("ssh-dss"))
    }

    /// The sign-in signature is asked about under a name of its own, so a
    /// consent to the `ssh-rsa` host key does not cover it; ssh is given
    /// `ssh-rsa`, which `ssh -Q sig` lists.
    @Test func theSHA1SignInIsAFamilyOfItsOwn() throws {
        #expect(SSHLegacyAlgorithm.family(of: SSHLegacyAlgorithm.rsaSHA1SignIn) == .signIn)
        #expect(SSHLegacyAlgorithmFamily.signIn.sshName(SSHLegacyAlgorithm.rsaSHA1SignIn) == "ssh-rsa")
        #expect(SSHLegacyAlgorithmFamily.signIn.failureWords == nil)
        let support = SSHAlgorithmSupport(lists: [.hostKey: ["ssh-rsa"], .signIn: ["rsa-sha2-256"]])
        #expect(support.supports("ssh-rsa"))
        #expect(!support.supports(SSHLegacyAlgorithm.rsaSHA1SignIn))
        #expect(try SystemSSHConfig.legacyLines(["ssh-rsa", SSHLegacyAlgorithm.rsaSHA1SignIn])
            == ["  HostKeyAlgorithms +ssh-rsa", "  PubkeyAcceptedAlgorithms +ssh-rsa"])
    }

    /// What ssh 10.6p1 printed at `LogLevel DEBUG` against sshd 10.6p1
    /// restricted with `PubkeyAcceptedAlgorithms ssh-rsa`, the lines around
    /// the skipped key.
    static let skippedKey = """
        debug1: SSH2_MSG_EXT_INFO received\r
        debug1: kex_ext_info_client_parse: server-sig-algs=<ssh-rsa>\r
        debug1: kex_ext_info_check_ver: publickey-hostbound@openssh.com=<0>\r
        debug1: SSH2_MSG_SERVICE_ACCEPT received\r
        debug1: SSH2_MSG_EXT_INFO received\r
        debug1: kex_ext_info_client_parse: server-sig-algs=<ssh-rsa>\r
        debug1: Authentications that can continue: publickey\r
        debug1: Next authentication method: publickey\r
        debug1: Skipping ssh-rsa key /tmp/bs-x/id0.pub - corresponding algorithm not supported by server\r
        debug1: No more authentication methods to try.\r
        berry@127.0.0.1: Permission denied (publickey).\r
        """

    /// What ssh 10.6p1 printed at `LogLevel DEBUG` against sshd 6.6.1p1 of
    /// the ubuntu:14.04 image, which sends no `server-sig-algs`, the lines
    /// around the refused key (`send_pubkey_test()` in sshconnect2.c).
    static let noServerSigAlgs = """
        debug1: Authentications that can continue: publickey\r
        debug1: Next authentication method: publickey\r
        debug1: Offering public key: /tmp/bs-x/id0.pub RSA SHA256:abc explicit\r
        debug1: send_pubkey_test: no mutual signature algorithm\r
        debug1: No more authentication methods to try.\r
        root@127.0.0.1: Permission denied (publickey).\r
        """

    @Test func aKeySkippedForSHA1OnlyIsReadFromEitherServer() {
        #expect(SSHSignInFailure.needsSHA1(stderr: Self.skippedKey, publicKeyPath: "/tmp/bs-x/id0.pub"))
        #expect(SSHSignInFailure.needsSHA1(stderr: Self.noServerSigAlgs, publicKeyPath: "/tmp/bs-x/id0.pub"))
    }

    @Test func anyOtherRefusalIsNotReadAsOne() {
        let path = "/tmp/bs-x/id0.pub"
        // Another key's line.
        #expect(!SSHSignInFailure.needsSHA1(stderr: Self.skippedKey, publicKeyPath: "/tmp/bs-x/id1.pub"))
        // A server that accepts no RSA signature: SHA-1 would not help.
        #expect(!SSHSignInFailure.needsSHA1(
            stderr: Self.skippedKey.replacingOccurrences(of: "<ssh-rsa>", with: "<ssh-ed25519>"), publicKeyPath: path))
        // A server that lists SHA-2: the key was skipped for another reason.
        #expect(!SSHSignInFailure.needsSHA1(
            stderr: Self.skippedKey.replacingOccurrences(of: "<ssh-rsa>", with: "<ssh-rsa,rsa-sha2-256>"),
            publicKeyPath: path))
        // A server that sent `server-sig-algs` cannot cause the line of one
        // that sent none.
        #expect(!SSHSignInFailure.needsSHA1(
            stderr: "debug1: kex_ext_info_client_parse: server-sig-algs=<ssh-ed25519>\n" + Self.noServerSigAlgs,
            publicKeyPath: path))
        // Part of a line, as a banner could print it, is not the line.
        #expect(!SSHSignInFailure.needsSHA1(
            stderr: "Welcome. debug1: send_pubkey_test: no mutual signature algorithm\n", publicKeyPath: path))
        // A key the server does not authorize.
        #expect(!SSHSignInFailure.needsSHA1(stderr: """
            debug1: kex_ext_info_client_parse: server-sig-algs=<ssh-ed25519,rsa-sha2-256,rsa-sha2-512>
            debug1: Offering public key: /tmp/bs-x/id0.pub RSA SHA256:abc agent
            debug1: Authentications that can continue: publickey
            berry@127.0.0.1: Permission denied (publickey).
            """, publicKeyPath: path))
    }

    @Test func eachAlgorithmBelongsToOneFamily() {
        #expect(SSHLegacyAlgorithm.family(of: "diffie-hellman-group14-sha1") == .keyExchange)
        #expect(SSHLegacyAlgorithm.family(of: "ssh-rsa") == .hostKey)
        #expect(SSHLegacyAlgorithm.family(of: "3des-cbc") == .cipher)
        #expect(SSHLegacyAlgorithm.family(of: "ssh-dss") == nil)
        #expect(SSHLegacyAlgorithm.family(of: "curve25519-sha256") == nil)
        #expect(SSHLegacyAlgorithm.family(of: "aes128-cbc\nHost *") == nil)
    }

    /// The server that failed is the first jump host whose ssh did not
    /// mark that it signed in, or the SSH host when every one did.
    @Test func theServerThatFailedFollowsTheLastSignedInJumpHost() {
        #expect(SystemSSHEngine.firstNotSignedIn(signedIn: [], count: 1) == 0)
        #expect(SystemSSHEngine.firstNotSignedIn(signedIn: [false], count: 2) == 0)
        #expect(SystemSSHEngine.firstNotSignedIn(signedIn: [true], count: 2) == 1)
        #expect(SystemSSHEngine.firstNotSignedIn(signedIn: [true, false], count: 3) == 1)
        #expect(SystemSSHEngine.firstNotSignedIn(signedIn: [true, true], count: 3) == 2)
    }

    /// A diagnosing run that throws keeps a cancel, a changed host key and a
    /// control socket that could not be made, and leaves any other error to the first failure.
    @Test func aDiagnosisKeepsACancelAChangedHostKeyAndAMissingControlSocket() {
        let first = DriverError.connectionFailed("SSH: ssh exited with status 255")
        let changed = DriverError.sshHostKeyChanged(host: "10.0.0.1", port: 22, stored: "SHA256:a", presented: "SHA256:b")
        // DriverError is not Equatable; its reflection names the case and
        // every associated value.
        func ends(_ error: any Error, as expected: DriverError) -> Bool {
            String(reflecting: SystemSSHEngine.diagnosisError(error, first: first)) == String(reflecting: expected)
        }
        #expect(SystemSSHEngine.diagnosisError(CancellationError(), first: first) is CancellationError)
        let refused = SystemSSHEngine.ControlSocketRefused()
        #expect(SystemSSHEngine.diagnosisError(refused, first: first) is SystemSSHEngine.ControlSocketRefused)
        #expect(ends(changed, as: changed))
        #expect(ends(DriverError.connectionFailed("other"), as: first))
        #expect(ends(SSHKeyError.malformed, as: first))
    }

    /// Whether the agent signs in with SHA-1 `ssh-rsa` for each server of
    /// a route whose outdated algorithms are `legacy`, in route order.
    private func sha1SignIn(_ legacy: [[String]]) throws -> [Bool] {
        guard case .privateKey(let key) = try LocalSSHServer.fixtureRSAKey() else { throw SSHKeyError.malformed }
        let store = makeIsolatedKnownHosts()
        let route = legacy.indices.map { index in
            SSHHop(host: "10.0.0.\(index + 1)", port: 22, username: "user\(index)", credential: .privateKey(key),
                   knownHosts: store)
        }
        let hops = SystemSSHEngine.agentHops(
            route: route, keys: route.map { _ in SSHIdentity(signer: .file(key)) }, legacy: legacy,
            checks: route.map { SystemSSHConfig.HostKeyCheck.from(store, host: $0.host, port: $0.port) },
            outcomes: route.map { _ in SSHAgentOutcome() })
        #expect(hops.map(\.username) == route.map(\.username))
        return hops.map(\.allowsSHA1SignIn)
    }

    /// The agent signs with SHA-1 for a server only once SHA-1 sign-in was
    /// allowed for it, and for no other server of the route.
    @Test func theAgentSignsWithSHA1OnlyForAServerAllowedSHA1SignIn() throws {
        let sha1 = SSHLegacyAlgorithm.rsaSHA1SignIn
        #expect(try sha1SignIn([[sha1]]) == [true])
        #expect(try sha1SignIn([[]]) == [false])
        #expect(try sha1SignIn([[sha1], []]) == [true, false])
        #expect(try sha1SignIn([[], [sha1]]) == [false, true])
        #expect(try sha1SignIn([[], [sha1], []]) == [false, true, false])
    }

    /// Allowing the `ssh-rsa` host key algorithm, or any other outdated
    /// algorithm, allows no SHA-1 signature from the key.
    @Test func anotherOutdatedAlgorithmAllowsNoSHA1SignIn() throws {
        #expect(try sha1SignIn([["ssh-rsa"]]) == [false])
        #expect(try sha1SignIn([["diffie-hellman-group14-sha1", "ssh-rsa", "aes128-cbc"]]) == [false])
        #expect(try sha1SignIn([["ssh-rsa"], [SSHLegacyAlgorithm.rsaSHA1SignIn, "ssh-rsa"]]) == [false, true])
    }
}
