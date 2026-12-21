import BerryDriverKit
import Foundation
import Testing

@testable import BerryTunnel

/// The generated file is read back by the real parser, `ssh -G`, which
/// prints the configuration ssh would use and connects to nothing. It
/// prints every forwarding host in brackets.
@Suite("System ssh configuration")
struct SystemSSHConfigTests {
    private static let ed25519Key = SSHHostPublicKey(
        wireBlob: Data(SSHWire.string(Array("ssh-ed25519".utf8)) + SSHWire.string([UInt8](repeating: 7, count: 32))))!

    private func config(
        host: String = "bastion.example.com", port: Int = 2222, username: String = "deploy",
        target: SSHForwardTarget = SSHForwardTarget(host: "db.internal", port: 5432),
        forwardSocketPath: String = "/tmp/bs-test/f",
        hostKeyCheck: SystemSSHConfig.HostKeyCheck = .firstUse,
        agentSocketPath: String = "/tmp/bs-test/a", publicKeyPath: String = "/tmp/bs-test/id.pub",
        knownHostsPath: String = "/tmp/bs-test/known_hosts", tcpForwardPort: Int? = nil,
        jumps: [SystemSSHConfig.Jump] = []
    ) -> SystemSSHConfig {
        SystemSSHConfig(
            host: host, port: port, username: username, target: target, forwardSocketPath: forwardSocketPath,
            keepAlive: SSHKeepAlive(interval: .seconds(15), maxMissed: 3), hostKeyCheck: hostKeyCheck,
            agentSocketPath: agentSocketPath, publicKeyPath: publicKeyPath, knownHostsPath: knownHostsPath,
            tcpForwardPort: tcpForwardPort, jumps: jumps)
    }

    private func jump(
        host: String = "edge.example.com", port: Int = 22, username: String = "hop",
        hostKeyCheck: SystemSSHConfig.HostKeyCheck = .firstUse, agentSocketPath: String = "./a0",
        publicKeyPath: String = "/tmp/bs-test/id0.pub"
    ) -> SystemSSHConfig.Jump {
        SystemSSHConfig.Jump(
            host: host, port: port, username: username, hostKeyCheck: hostKeyCheck, agentSocketPath: agentSocketPath,
            publicKeyPath: publicKeyPath)
    }

    /// `ssh -G -F <file> <alias>`, by default the SSH host's, as a map from
    /// each lower-case option name to its values in order.
    private func parsed(_ config: SystemSSHConfig, alias: String? = nil) throws -> [String: [String]] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ssh-g-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("config")
        try config.render().write(to: file, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-G", "-F", file.path, alias ?? config.alias]
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": directory.path]
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let errorText = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "ssh -G: \(errorText)")
        var options: [String: [String]] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            options[String(parts[0]), default: []].append(parts.count > 1 ? String(parts[1]) : "")
        }
        return options
    }

    @Test func sshReadsEveryValueAsWritten() throws {
        let options = try parsed(config())
        #expect(options["hostname"] == ["bastion.example.com"])
        #expect(options["port"] == ["2222"])
        #expect(options["user"] == ["deploy"])
        #expect(options["hostkeyalias"] == ["hop0"])
        #expect(options["identityagent"] == ["/tmp/bs-test/a"])
        #expect(options["identityfile"] == ["/tmp/bs-test/id.pub"])
        #expect(options["identitiesonly"] == ["yes"])
        #expect(options["userknownhostsfile"] == ["/tmp/bs-test/known_hosts"])
        #expect(options["globalknownhostsfile"] == ["/dev/null"])
        #expect(options["localforward"] == ["/tmp/bs-test/f [db.internal]:5432"])
        #expect(options["serveraliveinterval"] == ["15"])
        #expect(options["serveralivecountmax"] == ["3"])
        #expect(options["exitonforwardfailure"] == ["yes"])
        #expect(options["streamlocalbindunlink"] == ["yes"])
        #expect(options["controlmaster"] == ["false"])
        #expect(options["controlpath"] == nil || options["controlpath"] == ["none"])
        #expect(options["updatehostkeys"] == ["false"])
        #expect(options["checkhostip"] == ["no"])
        #expect(options["passwordauthentication"] == ["no"])
        #expect(options["kbdinteractiveauthentication"] == ["no"])
        #expect(options["preferredauthentications"] == ["publickey"])
        #expect(options["permitlocalcommand"] == ["no"] && options["localcommand"] == nil)
    }

    /// An RSA key signs in with SHA-2 only, unless SHA-1 `ssh-rsa` sign-in
    /// is allowed for the server: then `ssh-rsa` comes last, in that
    /// server's block alone, after rsa-sha2-512 and rsa-sha2-256.
    @Test func anRSAKeySignsWithSHA1OnlyForTheServerItIsAllowedFor() throws {
        var allowed = jump(port: 2200)
        allowed.legacyAlgorithms = [SSHLegacyAlgorithm.rsaSHA1SignIn]
        let route = config(jumps: [jump(), allowed])
        for alias in ["hop0", "hop2"] {
            let accepted = try list(parsed(route, alias: alias), "pubkeyacceptedalgorithms")
            #expect(!accepted.contains("ssh-rsa"), "\(alias)")
            #expect(accepted.contains("rsa-sha2-512") && accepted.contains("rsa-sha2-256"), "\(alias)")
        }
        let defaults = try list(parsed(route, alias: "hop0"), "pubkeyacceptedalgorithms")
        #expect(try list(parsed(route, alias: "hop1"), "pubkeyacceptedalgorithms") == defaults + ["ssh-rsa"])
        for name in ["kexalgorithms", "hostkeyalgorithms", "ciphers"] {
            #expect(try list(parsed(route, alias: "hop1"), name) == list(parsed(route, alias: "hop0"), name))
        }
    }

    /// The engine's sockets, named relative to ssh's working folder, and
    /// the port on 127.0.0.1 listed before the socket.
    @Test func socketsRelativeToTheWorkingFolderAndALoopbackPortAreReadAsForwards() throws {
        let options = try parsed(config(forwardSocketPath: "./f", agentSocketPath: "./a", tcpForwardPort: 40123))
        #expect(options["identityagent"] == ["./a"])
        #expect(options["localforward"] == ["[127.0.0.1]:40123 [db.internal]:5432", "./f [db.internal]:5432"])
    }

    @Test(arguments: ["./", "./a/b", "./..", "./.a", "./a b", "./%d", "./${HOME}", "./a\"b", "a"])
    func aRelativeSocketNameThatIsNotOneNameIsRefused(name: String) {
        #expect(throws: DriverError.self) { try config(agentSocketPath: name).render() }
        #expect(throws: DriverError.self) { try config(forwardSocketPath: name).render() }
    }

    @Test(arguments: [0, 65536])
    func aLoopbackPortOutsideTheTCPRangeIsRefused(port: Int) {
        #expect(throws: DriverError.self) { try config(tcpForwardPort: port).render() }
    }

    @Test func aPinnedKeyIsCheckedStrictlyAndWithoutAsking() throws {
        let pinned = config(hostKeyCheck: .pinnedKey(Self.ed25519Key))
        let options = try parsed(pinned)
        #expect(options["stricthostkeychecking"] == ["true"])
        #expect(options["batchmode"] == ["yes"])
        #expect(pinned.knownHosts == "hop0 \(Self.ed25519Key.openSSHString)\n")
    }

    @Test(arguments: [SystemSSHConfig.HostKeyCheck.firstUse, .pinnedFingerprint("SHA256:abc")])
    func anythingElseAsksTheAskpassProgram(check: SystemSSHConfig.HostKeyCheck) throws {
        let asking = config(hostKeyCheck: check)
        let options = try parsed(asking)
        #expect(options["stricthostkeychecking"] == ["ask"])
        #expect(options["batchmode"] == ["no"])
        #expect(asking.knownHosts == "")
    }

    @Test func anIPv6TargetIsBracketedAndAZoneKeepsItsPercentSign() throws {
        let options = try parsed(config(
            host: "fe80::1%en0", target: SSHForwardTarget(host: "fd00::5", port: 5432)))
        #expect(options["hostname"] == ["fe80::1%en0"])
        #expect(options["localforward"] == ["/tmp/bs-test/f [fd00::5]:5432"])
    }

    @Test(arguments: [
        "bastion example", "bastion\"", "bastion\nProxyCommand /bin/sh", "-oProxyCommand=sh", "bastion#x",
        "%h.example", "${HOME}", "bastion,other", "bastion\\x", "", "host%", "bastion%en0", "fe80::1%en 0",
    ])
    func aHostThatCouldChangeTheConfigurationIsRefused(host: String) {
        #expect(throws: DriverError.self) { try config(host: host).render() }
    }

    /// Each name is refused with the reason: a value that would end the
    /// line or the quoted value, a `%` or `${` that ssh would expand, a
    /// character OpenSSH 10.0 refuses in any configured user name, or one
    /// that would make the name in a message differ from its bytes.
    @Test(arguments: [
        ("", "it is empty"), ("-l", "it starts with -"), (" -l", "it has - after white space"),
        ("a -b", "it has - after white space"), ("deploy\"", "it contains \","), ("o'brien", "it contains ',"),
        ("a`b", "it contains `,"), ("a;b", "it contains ;,"), ("a&b", "it contains &,"),
        ("a<b", "it contains <,"), ("a>b", "it contains >,"), ("a|b", "it contains |,"),
        ("a(b", "it contains (,"), ("a)b", "it contains ),"), ("a{b", "it contains {,"),
        ("a}b", "it contains },"), ("${USER}", "it contains {,"), ("a%h", "it contains %"),
        ("100%", "it contains %"), ("CORP\\", "it ends with \\"), ("deploy\nProxyCommand sh", "a control character"),
        ("a\tb", "a control character"), ("a\r\nb", "a control character"), ("a\u{0}b", "a control character"),
        ("a\u{7F}b", "a control character"), ("a\u{85}b", "a control character"),
        ("a\u{2028}b", "it contains a line or paragraph separator"),
        ("a\u{2029}b", "it contains a line or paragraph separator"),
        ("a\u{202E}b", "it contains an invisible formatting character"),
        ("a\u{200B}b", "it contains an invisible formatting character"),
        ("\u{FEFF}alice", "it contains an invisible formatting character"),
        ("a\u{AD}b", "it contains an invisible formatting character"),
        (String(repeating: "a", count: 256), "longer than 255 bytes"),
        (String(repeating: "é", count: 128), "longer than 255 bytes"),
    ])
    func aUserNameThatCouldChangeTheConfigurationIsRefused(username: String, reason: String) {
        let error = #expect(throws: DriverError.self) { try config(username: username).render() }
        guard case .connectionFailed(let message) = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(message.hasPrefix("SSH: the SSH user name \""), "\(message)")
        #expect(message.contains(reason), "\(message)")
    }

    /// The error shows the name as typed, a backslash or quote included,
    /// with only the characters that would not be seen written as escapes.
    @Test(arguments: [
        ("o'brien", #""o'brien""#), ("CORP\\", #""CORP\""#), ("deploy\"", #""deploy"""#),
        ("deploy\nProxyCommand sh", #""deploy\nProxyCommand sh""#), ("a\tb", #""a\tb""#),
        ("a\r\nb", #""a\r\nb""#), ("a\u{0}b", #""a\0b""#), ("a\u{7F}b", #""a\u{7F}b""#),
        ("dé\u{85}", #""dé\u{85}""#), ("a\u{2028}b", #""a\u{2028}b""#), ("a\u{202E}lice", #""a\u{202E}lice""#),
        ("\u{FEFF}alice", #""\u{FEFF}alice""#),
    ])
    func aRefusedUserNameIsQuotedAsTyped(username: String, quoted: String) {
        let error = #expect(throws: DriverError.self) { try config(username: username).render() }
        guard case .connectionFailed(let message) = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(message.hasPrefix("SSH: the SSH user name \(quoted) cannot be passed to the system ssh: "), "\(message)")
    }

    /// The reason names the macOS releases whose ssh refuses the name, a
    /// version a user knows more readily than that of OpenSSH.
    @Test(arguments: [
        ("o'brien", "it contains ', which OpenSSH 10.0 (the ssh of macOS 26.0 to 26.2) refuses in a user name"),
        ("a\"b", "it contains \", which OpenSSH 10.0 (the ssh of macOS 26.0 to 26.2) refuses in a user name"),
        ("-l", "it starts with -, which OpenSSH 10.0 (the ssh of macOS 26.0 to 26.2) refuses in a user name"),
        ("a -b", "it has - after white space, which OpenSSH 10.0 (the ssh of macOS 26.0 to 26.2) refuses in a user name"),
        ("CORP\\", "it ends with \\, which OpenSSH 10.0 (the ssh of macOS 26.0 to 26.2) refuses in a user name"),
        ("100%", """
            it contains %, which OpenSSH 10.0 and later expand as a token and OpenSSH 9.8 and 9.9 (the ssh of \
            macOS 15) keep as typed
            """),
    ])
    func aRefusedUserNameNamesTheMacOSReleasesThatRefuseIt(username: String, reason: String) {
        let error = #expect(throws: DriverError.self) { try config(username: username).render() }
        guard case .connectionFailed(let message) = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(message.hasSuffix(": " + reason), "\(message)")
    }

    @Test(arguments: ["db internal", "db\"", "-db", "fe80::1%en0", "db\nLocalCommand x", "${HOST}", ""])
    func aTargetThatCouldChangeTheConfigurationIsRefused(host: String) {
        #expect(throws: DriverError.self) {
            try config(target: SSHForwardTarget(host: host, port: 5432)).render()
        }
    }

    @Test(arguments: [0, 65536, -1])
    func aPortOutsideTheTCPRangeIsRefused(port: Int) {
        #expect(throws: DriverError.self) { try config(port: port).render() }
        #expect(throws: DriverError.self) {
            try config(target: SSHForwardTarget(host: "db", port: port)).render()
        }
    }

    @Test(arguments: ["relative/a", "~/a", "/tmp/%d/a", "/tmp/${HOME}/a", "/tmp/a\"b", "/tmp/a\nHost x", "/tmp/a#b"])
    func aPathThatWouldBeExpandedOrEndTheValueIsRefused(path: String) {
        #expect(throws: DriverError.self) { try config(agentSocketPath: path).render() }
        #expect(throws: DriverError.self) { try config(knownHostsPath: path).render() }
        #expect(throws: DriverError.self) { try config(forwardSocketPath: path).render() }
    }

    /// Each server of the route has its own block: its own host key alias,
    /// key and agent socket, the one before it as its `ProxyJump`, and the
    /// forwards only on the SSH host's.
    @Test func eachServerOfTheRouteHasItsOwnBlock() throws {
        let route = config(
            hostKeyCheck: .pinnedKey(Self.ed25519Key), agentSocketPath: "./a2", publicKeyPath: "/tmp/bs-test/id2.pub",
            jumps: [
                jump(),
                jump(host: "10.0.0.2", port: 2200, username: "inner", agentSocketPath: "./a1",
                     publicKeyPath: "/tmp/bs-test/id1.pub"),
            ])
        #expect(route.alias == "hop2")

        let first = try parsed(route, alias: "hop0")
        #expect(first["hostname"] == ["edge.example.com"] && first["port"] == ["22"] && first["user"] == ["hop"])
        #expect(first["hostkeyalias"] == ["hop0"])
        #expect(first["proxyjump"] == nil)
        #expect(first["identityfile"] == ["/tmp/bs-test/id0.pub"])
        #expect(first["identityagent"] == ["./a0"])
        #expect(first["stricthostkeychecking"] == ["ask"])
        #expect(first["localforward"] == nil)
        #expect(first["exitonforwardfailure"] == ["no"])
        #expect(first["passwordauthentication"] == ["no"])
        #expect(first["forwardagent"] == ["no"])

        let second = try parsed(route, alias: "hop1")
        #expect(second["hostname"] == ["10.0.0.2"] && second["port"] == ["2200"] && second["user"] == ["inner"])
        #expect(second["hostkeyalias"] == ["hop1"])
        #expect(second["proxyjump"] == ["hop0"])
        #expect(second["identityfile"] == ["/tmp/bs-test/id1.pub"])
        #expect(second["identityagent"] == ["./a1"])
        #expect(second["localforward"] == nil)

        // The ssh of each jump host marks, in its working folder, that it
        // signed in.
        for (alias, options) in [("hop0", first), ("hop1", second)] {
            #expect(options["permitlocalcommand"] == ["yes"])
            #expect(options["localcommand"] == [": </dev/null 2>/dev/null >signed-in-\(alias)"])
        }

        let last = try parsed(route)
        #expect(last["permitlocalcommand"] == ["no"] && last["localcommand"] == nil)
        #expect(last["hostname"] == ["bastion.example.com"] && last["hostkeyalias"] == ["hop2"])
        #expect(last["proxyjump"] == ["hop1"])
        #expect(last["identityfile"] == ["/tmp/bs-test/id2.pub"])
        #expect(last["identityagent"] == ["./a2"])
        #expect(last["stricthostkeychecking"] == ["true"])
        #expect(last["localforward"] == ["/tmp/bs-test/f [db.internal]:5432"])
    }

    @Test func eachPinnedKeyIsListedUnderItsOwnAlias() {
        let other = SSHHostPublicKey(wireBlob: Data(
            SSHWire.string(Array("ssh-ed25519".utf8)) + SSHWire.string([UInt8](repeating: 8, count: 32))))!
        let route = config(
            hostKeyCheck: .pinnedKey(Self.ed25519Key),
            jumps: [jump(hostKeyCheck: .pinnedKey(other)), jump(hostKeyCheck: .pinnedFingerprint("SHA256:abc"))])
        #expect(route.knownHosts == "hop0 \(other.openSSHString)\nhop2 \(Self.ed25519Key.openSSHString)\n")
    }

    @Test(arguments: ["edge example", "edge\nProxyCommand sh", "-oProxyCommand=sh", "%h", ""])
    func aJumpHostThatCouldChangeTheConfigurationIsRefused(host: String) {
        #expect(throws: DriverError.self) { try config(jumps: [jump(host: host)]).render() }
        #expect(throws: DriverError.self) { try config(jumps: [jump(publicKeyPath: "/tmp/" + host + "%d")]).render() }
    }

    @Test(arguments: ["edge\nProxyCommand sh", "-oProxyCommand=sh", "%h", "", "edge\"", "${USER}", "edge -l"])
    func aJumpHostUserNameThatCouldChangeTheConfigurationIsRefused(username: String) {
        #expect(throws: DriverError.self) { try config(jumps: [jump(username: username)]).render() }
    }

    /// A jump host's user name is escaped as the SSH host's is.
    @Test func aJumpHostUserNameIsReadBackAsWritten() throws {
        let route = config(jumps: [jump(username: "CORP\\\\alice dé")])
        #expect(try parsed(route, alias: SystemSSHConfig.alias(0))["user"] == ["CORP\\\\alice dé"])
    }

    /// The server before a hop opens the connection to it, where an
    /// interface zone of this Mac means nothing; only the first server of
    /// the route, which this Mac connects to, may have one.
    @Test func onlyTheFirstServerOfTheRouteMayHaveAnIPv6Zone() throws {
        #expect(throws: DriverError.self) { try config(host: "fe80::1%en0", jumps: [jump()]).render() }
        #expect(throws: DriverError.self) {
            try config(jumps: [jump(), jump(host: "fe80::1%en0")]).render()
        }
        let options = try parsed(config(jumps: [jump(host: "fe80::1%en0")]), alias: SystemSSHConfig.alias(0))
        #expect(options["hostname"] == ["fe80::1%en0"])
    }

    @Test(arguments: [0, 65536])
    func aJumpHostPortOutsideTheTCPRangeIsRefused(port: Int) {
        #expect(throws: DriverError.self) { try config(jumps: [jump(port: port)]).render() }
    }

    @Test func theCheckFollowsWhatTheStorePins() {
        let store = makeIsolatedKnownHosts()
        #expect(SystemSSHConfig.HostKeyCheck.from(store, host: "bastion", port: 22) == .firstUse)

        _ = store.evaluate(host: "bastion", port: 22, fingerprint: "SHA256:only")
        #expect(SystemSSHConfig.HostKeyCheck.from(store, host: "bastion", port: 22) == .pinnedFingerprint("SHA256:only"))

        _ = store.evaluate(host: "keyed", port: 22, key: Self.ed25519Key)
        #expect(SystemSSHConfig.HostKeyCheck.from(store, host: "keyed", port: 22) == .pinnedKey(Self.ed25519Key))
    }

    @Test func aPinnedKeySshCannotLoadIsCheckedByItsFingerprint() {
        let store = makeIsolatedKnownHosts()
        let unknownType = SSHHostPublicKey(
            wireBlob: Data(SSHWire.string(Array("ssh-future".utf8)) + SSHWire.string([1, 2, 3])))!
        _ = store.evaluate(host: "bastion", port: 22, key: unknownType)
        #expect(
            SystemSSHConfig.HostKeyCheck.from(store, host: "bastion", port: 22)
                == .pinnedFingerprint(unknownType.fingerprint))
    }
}

/// Outdated algorithms are added to the block of the server they were
/// allowed for, after ssh's own defaults, and nowhere else.
extension SystemSSHConfigTests {
    private func list(_ options: [String: [String]], _ name: String) throws -> [String] {
        try #require(options[name]?.first).split(separator: ",").map(String.init)
    }

    @Test func withoutAllowedAlgorithmsTheListsAreSshsDefaults() throws {
        let plain = try parsed(config(jumps: [jump()]))
        let defaults = try parsed(SystemSSHConfig(
            host: "x", port: 22, username: "x", target: SSHForwardTarget(host: "x", port: 1),
            forwardSocketPath: "/tmp/bs-test/f", keepAlive: SSHKeepAlive(interval: .seconds(15), maxMissed: 3),
            hostKeyCheck: .firstUse, agentSocketPath: "/tmp/bs-test/a", publicKeyPath: "/tmp/bs-test/id.pub",
            knownHostsPath: "/tmp/bs-test/known_hosts"))
        for name in ["kexalgorithms", "hostkeyalgorithms", "ciphers"] {
            #expect(try list(plain, name) == list(defaults, name))
            #expect(!(try list(plain, name)).contains { SSHLegacyAlgorithm.family(of: $0) != nil })
        }
        #expect(try list(plain, "pubkeyacceptedalgorithms") == list(defaults, "pubkeyacceptedalgorithms"))
        #expect(!(try list(plain, "pubkeyacceptedalgorithms")).contains("ssh-rsa"))
        #expect(plain["loglevel"] == ["ERROR"])
    }

    /// `+` appends to ssh's default list, so every default algorithm is
    /// still preferred and the outdated one is chosen only when the server
    /// offers nothing else (`ssh -G` of OpenSSH 10.6p1).
    @Test func allowedAlgorithmsComeLastInTheirServersBlockOnly() throws {
        var allowed = jump(port: 2200)
        allowed.legacyAlgorithms = ["diffie-hellman-group14-sha1", "ssh-rsa", "aes128-cbc"]
        let route = config(jumps: [jump(), allowed])
        let defaults = try parsed(route, alias: "hop0")
        let second = try parsed(route, alias: "hop1")
        for (name, algorithm) in [
            ("kexalgorithms", "diffie-hellman-group14-sha1"), ("hostkeyalgorithms", "ssh-rsa"), ("ciphers", "aes128-cbc"),
        ] {
            #expect(try list(second, name) == list(defaults, name) + [algorithm])
        }
        let last = try parsed(route)
        for name in ["kexalgorithms", "hostkeyalgorithms", "ciphers"] {
            #expect(try list(last, name) == list(defaults, name))
        }
    }

    @Test func onlyTheNeededFamilyIsChanged() throws {
        var route = config()
        route.legacyAlgorithms = ["diffie-hellman-group1-sha1"]
        let options = try parsed(route)
        let defaults = try parsed(config())
        #expect(try list(options, "kexalgorithms").last == "diffie-hellman-group1-sha1")
        #expect(try list(options, "hostkeyalgorithms") == list(defaults, "hostkeyalgorithms"))
        #expect(try list(options, "ciphers") == list(defaults, "ciphers"))
        // The pin and its strict check are unchanged.
        #expect(options["hostkeyalias"] == ["hop0"])
    }

    @Test(arguments: ["ssh-dss", "curve25519-sha256", "aes128-cbc Host", "+aes128-cbc", "", "ssh-rsa sign-in\nHost *"])
    func anAlgorithmOutsideTheOutdatedListIsRefused(name: String) {
        var route = config()
        route.legacyAlgorithms = [name]
        #expect(throws: DriverError.self) { try route.render() }
        var jumped = jump()
        jumped.legacyAlgorithms = [name]
        #expect(throws: DriverError.self) { try config(jumps: [jumped]).render() }
    }

    /// The run that finds out why a server could not be reached logs at
    /// INFO for that server only: ssh prints a failed negotiation at INFO,
    /// and so is a server's banner, which the other servers' blocks keep
    /// out of what is read.
    @Test func theServerBeingDiagnosedAloneLogsAtInfo() throws {
        var route = config(jumps: [jump(), jump(port: 2200)])
        route.diagnosedServer = 1
        #expect(try parsed(route, alias: "hop0")["loglevel"] == ["ERROR"])
        #expect(try parsed(route, alias: "hop1")["loglevel"] == ["INFO"])
        #expect(try parsed(route)["loglevel"] == ["ERROR"])
        route.diagnosedServer = 2
        #expect(try parsed(route, alias: "hop1")["loglevel"] == ["ERROR"])
        #expect(try parsed(route)["loglevel"] == ["INFO"])
    }

    /// The run that finds out why an RSA key did not sign in logs at
    /// DEBUG, where ssh prints why it skipped the key, for that server only.
    @Test func theServerWhoseSignInIsDiagnosedAloneLogsAtDebug() throws {
        var route = config(jumps: [jump(), jump(port: 2200)])
        route.diagnosedServer = 1
        route.diagnosis = .signIn
        #expect(try parsed(route, alias: "hop0")["loglevel"] == ["ERROR"])
        #expect(try parsed(route, alias: "hop1")["loglevel"] == ["DEBUG"])
        #expect(try parsed(route)["loglevel"] == ["ERROR"])
    }
}
