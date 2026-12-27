import BerryDriverKit
import BerrySSHSupervisorCore
import Foundation
import Testing

@testable import BerryTunnel

/// The route whose configuration `Fixtures/SystemSSHConfig/route.config`
/// holds: as many servers as a route may have, an IPv6 first server with an
/// interface zone and IPv6 servers behind it, outdated algorithms allowed
/// for some servers, every host key check, one server being diagnosed, a
/// loopback port beside the forward socket, and characters other than
/// letters and digits in user names and paths. Names with a backslash,
/// white space or letters outside ASCII are read back by
/// `SystemSSHUserNameTests` instead, so the sandboxed check's expected
/// lines stay plain.
///
/// The release workflow gives the same file to the signed supervisor, which
/// runs `ssh -G` on it inside the App Sandbox (`check-sandboxed-ssh.sh`),
/// and requires the lines of `route.expected` in what ssh prints.
enum SystemSSHConfigFixture {
    static let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/SystemSSHConfig")
    static var configFile: URL { directory.appendingPathComponent("route.config") }
    static var expectedFile: URL { directory.appendingPathComponent("route.expected") }

    static let folder = "/tmp/bs check/Keys+@x"
    static let pinned = SSHHostPublicKey(
        wireBlob: Data(SSHWire.string(Array("ssh-ed25519".utf8)) + SSHWire.string([UInt8](repeating: 7, count: 32))))!

    static let users = ["svc.db-admin_01@corp+ro", "hop", "a", "ops@example.com"]

    /// The outdated algorithms allowed for the server at `index`: one of
    /// each family for some servers, every one of them across the route.
    static func legacy(_ index: Int) -> [String] {
        switch index {
        case 0: ["diffie-hellman-group14-sha1", "ssh-rsa", "aes256-cbc", SSHLegacyAlgorithm.rsaSHA1SignIn]
        case 3: ["diffie-hellman-group-exchange-sha1", "aes192-cbc"]
        case 7: ["diffie-hellman-group1-sha1", "aes128-cbc", "3des-cbc"]
        case 11: [SSHLegacyAlgorithm.rsaSHA1SignIn]
        case 15: ["ssh-rsa"]
        default: []
        }
    }

    static func check(_ index: Int) -> SystemSSHConfig.HostKeyCheck {
        switch index % 3 {
        case 0: .pinnedKey(pinned)
        case 1: .pinnedFingerprint("SHA256:47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU")
        default: .unknown
        }
    }

    static func host(_ index: Int) -> String {
        switch index {
        case 0: "fe80::1%en0"
        case _ where index % 3 == 0: "2001:db8::\(index)"
        case _ where index % 3 == 1: "jump-\(index).example.com"
        default: "10.0.\(index).1"
        }
    }

    static func port(_ index: Int) -> Int { index == 0 ? 22 : 2200 + index }
    static func user(_ index: Int) -> String { users[index % users.count] }
    static func publicKey(_ index: Int) -> String { "\(folder)/id\(index).pub" }
    static let diagnosed = 7

    /// The route of `SupervisorOptions.maximumAgentSockets` servers, named
    /// relative to ssh's working folder as the engine names them.
    static var route: SystemSSHConfig {
        let last = SupervisorOptions.maximumAgentSockets - 1
        return SystemSSHConfig(
            host: "db-bastion.internal", port: 2222, username: "deploy",
            target: SSHForwardTarget(host: "fd00::5", port: 5432), forwardSocketPath: "./f",
            keepAlive: SSHKeepAlive(interval: .seconds(15), maxMissed: 3), hostKeyCheck: check(last),
            agentSocketPath: SupervisorOptions.agentSocketName(last), publicKeyPath: publicKey(last),
            knownHostsPath: "\(folder)/known_hosts",
            controlSocketPath: SystemSSHFiles.controlSocketName,
            jumps: (0..<last).map { index in
                SystemSSHConfig.Jump(
                    host: host(index), port: port(index), username: user(index), hostKeyCheck: check(index),
                    agentSocketPath: SupervisorOptions.agentSocketName(index), publicKeyPath: publicKey(index),
                    legacyAlgorithms: legacy(index))
            },
            legacyAlgorithms: legacy(last), diagnosedServer: diagnosed)
    }
}

/// The configuration the system ssh engine writes, read back by the ssh of
/// this Mac with `ssh -G`, which prints the settings ssh would use for a
/// host and connects to nothing. ssh runs as the engine runs it: in the
/// folder that holds the file, with `-F ./config`.
///
/// The oldest macOS the app supports, 15.0, ships OpenSSH 9.8p1: Apple's
/// macOS 15.0 source release lists the project OpenSSH-341 (release.json of
/// tag macos-150 in github.com/apple-oss-distributions/distribution-macOS),
/// whose openssh/version.h reads OpenSSH_9.8 p1. macOS 15.5 and 15.6 ship
/// OpenSSH-346.120.3, 9.9p2. CI runs these tests on its macos-15 runner.
@Suite(
    "System ssh configuration read by the ssh of this Mac",
    .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh"), "/usr/bin/ssh is not installed"))
struct SystemSSHConfigCompatibilityTests {
    /// `ssh -G -F ./config <alias>` in a folder holding `text` as
    /// `config`, as a map from each lower-case option name to its values in
    /// order.
    static func resolve(_ text: String, alias: String) throws -> [String: [String]] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ssh-g-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try text.write(to: directory.appendingPathComponent("config"), atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-G", "-F", SystemSSHFiles.configName, alias]
        process.currentDirectoryURL = directory
        process.environment = ["PATH": "/usr/bin:/bin", "SHELL": "/bin/sh", "HOME": directory.path]
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let errorText = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "ssh -G \(alias): \(errorText)")
        var options: [String: [String]] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            options[String(parts[0]), default: []].append(parts.count > 1 ? String(parts[1]) : "")
        }
        return options
    }

    private func list(_ options: [String: [String]], _ name: String) throws -> [String] {
        try #require(options[name]?.first).split(separator: ",").map(String.init)
    }

    /// Every server of the longest route resolves to its own values, and
    /// the outdated algorithms allowed for it come last in their lists.
    @Test func everyServerOfTheLongestRouteResolvesAsWritten() throws {
        let route = SystemSSHConfigFixture.route
        let support = SSHAlgorithmSupport.query()
        let text = try route.render()
        let count = SupervisorOptions.maximumAgentSockets
        #expect(route.alias == SystemSSHConfig.alias(count - 1))
        let defaults = try Self.resolve("", alias: "plain")

        for index in 0..<count {
            let alias = SystemSSHConfig.alias(index)
            let options = try Self.resolve(text, alias: alias)
            let isSSHHost = index == count - 1
            let host = isSSHHost ? "db-bastion.internal" : SystemSSHConfigFixture.host(index)
            let port = isSSHHost ? 2222 : SystemSSHConfigFixture.port(index)
            let user = isSSHHost ? "deploy" : SystemSSHConfigFixture.user(index)
            #expect(options["hostname"] == [host], "\(alias)")
            #expect(options["port"] == [String(port)], "\(alias)")
            #expect(options["user"] == [user], "\(alias)")
            #expect(options["hostkeyalias"] == [alias], "\(alias)")
            #expect(options["proxyjump"] == (index == 0 ? nil : [SystemSSHConfig.alias(index - 1)]), "\(alias)")
            #expect(options["identityagent"] == [SupervisorOptions.agentSocketName(index)], "\(alias)")
            #expect(options["identityfile"] == [SystemSSHConfigFixture.publicKey(index)], "\(alias)")
            #expect(options["identitiesonly"] == ["yes"], "\(alias)")
            #expect(options["userknownhostsfile"] == ["\(SystemSSHConfigFixture.folder)/known_hosts"], "\(alias)")
            #expect(options["globalknownhostsfile"] == ["/dev/null"], "\(alias)")
            let asks = SystemSSHConfigFixture.check(index).asks
            #expect(options["stricthostkeychecking"] == [asks ? "ask" : "true"], "\(alias)")
            #expect(options["batchmode"] == [asks ? "no" : "yes"], "\(alias)")
            #expect(options["loglevel"] == [index == SystemSSHConfigFixture.diagnosed ? "INFO" : "ERROR"], "\(alias)")
            #expect(options["permitlocalcommand"] == [isSSHHost ? "no" : "yes"], "\(alias)")

            let allowed = SystemSSHConfigFixture.legacy(index)
            for name in allowed {
                #expect(support.supports(name), "the ssh of this Mac does not list \(name) in ssh -Q")
            }
            for family in SSHLegacyAlgorithmFamily.allCases {
                let name = family.directive.lowercased()
                let added = allowed.filter { SSHLegacyAlgorithm.family(of: $0) == family }.map(family.sshName)
                #expect(try list(options, name) == list(defaults, name) + added, "\(alias) \(name)")
            }
            if isSSHHost {
                #expect(options["localforward"] == ["./f [fd00::5]:5432"])
                #expect(options["exitonforwardfailure"] == ["yes"])
                #expect(options["streamlocalbindunlink"] == ["yes"])
                #expect(options["controlmaster"] == ["ask"])
                #expect(options["controlpath"] == ["./m"])
            } else {
                #expect(options["localforward"] == nil, "\(alias)")
                #expect(options["controlmaster"] == ["false"], "\(alias)")
                #expect(options["controlpath"] == nil, "\(alias)")
                #expect(options["localcommand"] == [": </dev/null 2>/dev/null >signed-in-\(alias)"], "\(alias)")
            }
        }
    }

    /// The fixture the release workflow checks inside the App Sandbox is
    /// what the generator writes for the route, so the check runs the
    /// generator's current output. With `BERRYDB_REGENERATE_SSH_FIXTURE=1`
    /// the test writes the fixture instead; `route.expected` is kept by
    /// hand, and the next test checks it against what ssh prints.
    @Test func theFixtureIsWhatTheGeneratorWrites() throws {
        let rendered = try SystemSSHConfigFixture.route.render()
        if ProcessInfo.processInfo.environment["BERRYDB_REGENERATE_SSH_FIXTURE"] == "1" {
            try rendered.write(to: SystemSSHConfigFixture.configFile, atomically: true, encoding: .utf8)
        }
        let written = try String(contentsOf: SystemSSHConfigFixture.configFile, encoding: .utf8)
        #expect(
            written == rendered,
            """
            Fixtures/SystemSSHConfig/route.config is not the generator's output: run \
            BERRYDB_REGENERATE_SSH_FIXTURE=1 swift test --filter theFixtureIsWhatTheGeneratorWrites
            """)
    }

    /// Every line the sandboxed check requires is one ssh prints for the
    /// fixture's SSH host.
    @Test func sshPrintsEveryLineTheSandboxedCheckRequires() throws {
        let written = try String(contentsOf: SystemSSHConfigFixture.configFile, encoding: .utf8)
        let expected = try String(contentsOf: SystemSSHConfigFixture.expectedFile, encoding: .utf8)
            .split(separator: "\n").map(String.init)
        #expect(expected.count >= 10)
        let printed = try Self.resolve(written, alias: SystemSSHConfigFixture.route.alias)
            .flatMap { name, values in values.map { "\(name) \($0)" } }
        for line in expected {
            #expect(printed.contains(line), "ssh -G does not print \(line.debugDescription)")
        }
    }

    /// The supervisor's check runs ssh on the file the engine names, and
    /// accepts the alias of every server a route may have.
    @Test func theSupervisorsCheckReadsWhatTheEngineWrites() {
        #expect(SupervisorCheck.configName == SystemSSHFiles.configName)
        for index in 0..<SupervisorOptions.maximumAgentSockets {
            let alias = SystemSSHConfig.alias(index)
            #expect(SupervisorCheck(arguments: [SupervisorCheck.command, "--alias", alias])?.alias == alias)
        }
    }
}
