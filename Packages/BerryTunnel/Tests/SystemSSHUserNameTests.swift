import BerryDriverKit
import Foundation
import Testing

@testable import BerryTunnel

/// The user names the system ssh engine writes into the `User` directive,
/// read back by the ssh of this Mac with `ssh -G`, which prints the value
/// ssh would sign in with. Every name that is written must come back as
/// the same bytes, since the agent signs only for the user name of its
/// profile (`SSHAgentServer`) and the server checks the name ssh sends.
@Suite(
    "System ssh user names",
    .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh"), "/usr/bin/ssh is not installed"))
struct SystemSSHUserNameTests {
    /// Names that worked with the in-process engine: a Windows domain
    /// account, white space, letters outside ASCII in both Unicode normal
    /// forms, and punctuation with no meaning inside a quoted value. The
    /// ssh of this Mac reads each back as written, and the check of
    /// OpenSSH 10.0, which no test runner has, accepts each. `à-b` and
    /// U+00A0 before `-` pass that check only in the C locale, the one
    /// ssh runs in (`SupervisorEnvironment`).
    static let accepted = [
        "deploy", "CORP\\alice", "CORP\\\\alice", "\\alice", "a\\b\\c", "first last", "first  last", " alice",
        "alice ", "dé", "de\u{301}", "Ελένη", "用户", "Šarūnas", "José-Luis", "ノ-", "🫐", "ops@example.com",
        "alice@CORP.EXAMPLE", "svc.db-admin_01@corp+ro", "a#b", "#alice", "a=b", "=alice", "HOST$", "a$b", "$",
        "a,b", "~alice", "a*b?", "a!b", "a[b]", "a^b", "a:b", "a/b", "a\u{A0}b", "a-b", "a\\ b", "a\\\u{301}",
        "à-b", "a\u{A0}-b",
        String(repeating: "a", count: 255), String(repeating: "é", count: 127),
    ]

    @Test(arguments: accepted)
    func anAcceptedNameIsReadBackAsWritten(name: String) throws {
        #expect(try Self.userReadBySSH(name) == Array(name.utf8))
        #expect(OpenSSH10_0.acceptsConfiguredUser(Array(name.utf8)), "\(name.debugDescription)")
    }

    /// Random names over an alphabet that mixes every kind of character
    /// the rules tell apart. Each name is either refused or read back by
    /// ssh as the same bytes, and OpenSSH 10.0 would accept every name
    /// that is written. The seed is fixed so a failure reproduces.
    @Test func everyNameIsRefusedOrReadBackAsWritten() throws {
        let alphabet: [Character] = [
            "a", "Z", "0", ".", "_", "-", "@", "+", " ", "\\", "\"", "'", "`", "#", "=", "$", "{", "}", "%", ",",
            ";", "&", "|", "<", ">", "(", ")", "!", "*", "~", "é", "e\u{301}", "用", "\u{A0}", "\t", "\n", "\r\n",
            "\u{7F}", "\u{85}", "\u{2028}", "\u{200B}", "\0",
        ]
        var random = SplitMix64(seed: 0x5EED_0F_55)
        var written = 0
        for _ in 0..<300 {
            let length = Int(random.next() % 8) + 1
            let name = String((0..<length).map { _ in alphabet[Int(random.next() % UInt64(alphabet.count))] })
            guard (try? SystemSSHConfig.username(name)) != nil else { continue }
            written += 1
            #expect(try Self.userReadBySSH(name) == Array(name.utf8), "\(name.debugDescription)")
            #expect(OpenSSH10_0.acceptsConfiguredUser(Array(name.utf8)), "\(name.debugDescription)")
        }
        #expect(written >= 30)
    }

    /// Longer random names over characters that are each accepted alone,
    /// weighted toward the backslash, the space and `-`, whose runs and
    /// order decide whether a name is written and how it is escaped.
    @Test func longerNamesOfAcceptedCharactersAreRefusedOrReadBackAsWritten() throws {
        let alphabet: [Character] = [
            "\\", "\\", "\\", " ", " ", "-", "-", "a", "é", "#", "$", "@", "=", "\u{A0}",
        ]
        var random = SplitMix64(seed: 0xBAC_5_1A5)
        var written = 0
        for _ in 0..<200 {
            let length = Int(random.next() % 16) + 2
            let name = String((0..<length).map { _ in alphabet[Int(random.next() % UInt64(alphabet.count))] })
            #expect(
                ((try? SystemSSHConfig.username(name)) != nil) == OpenSSH10_0.acceptsConfiguredUser(Array(name.utf8)),
                "\(name.debugDescription)")
            guard (try? SystemSSHConfig.username(name)) != nil else { continue }
            written += 1
            #expect(try Self.userReadBySSH(name) == Array(name.utf8), "\(name.debugDescription)")
        }
        #expect(written >= 50)
    }

    /// The bytes `ssh -G` prints on its `user` line for a configuration
    /// whose SSH host signs in as `name`, run as the supervisor runs ssh:
    /// in the folder holding the file, with only the variables it passes.
    static func userReadBySSH(_ name: String) throws -> [UInt8] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ssh-g-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = SystemSSHConfig(
            host: "bastion.example.com", port: 22, username: name,
            target: SSHForwardTarget(host: "db.internal", port: 5432), forwardSocketPath: "./f",
            keepAlive: SSHKeepAlive(interval: .seconds(15), maxMissed: 3), hostKeyCheck: .firstUse,
            agentSocketPath: "./a0", publicKeyPath: "/tmp/bs-test/id.pub", knownHostsPath: "/tmp/bs-test/known_hosts")
        try Data(config.render().utf8).write(to: directory.appendingPathComponent(SystemSSHFiles.configName))

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-G", "-F", SystemSSHFiles.configName, config.alias]
        process.currentDirectoryURL = directory
        process.environment = ["PATH": "/usr/bin:/bin", "SHELL": "/bin/sh", "HOME": directory.path]
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let printed = [UInt8](output.fileHandleForReading.readDataToEndOfFile())
        let errorText = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "ssh -G for \(name.debugDescription): \(errorText)")
        let prefix = Array("user ".utf8)
        let line = try #require(printed.split(separator: UInt8(ascii: "\n")).first { $0.starts(with: prefix) })
        return Array(line.dropFirst(prefix.count))
    }
}

/// `valid_ruser()` of ssh.c in OpenSSH 10.0p1, which that release applies
/// to every `User` read from a configuration file, after expansion and
/// before `ssh -G` prints anything. macOS 26.0 to 26.2 ship it (Apple's
/// OpenSSH-354.0.3, whose version.h reads OpenSSH_10.0), so a name it
/// refuses fails there whatever this Mac's ssh accepts. ssh runs in the
/// C locale, the supervisor passing no locale variable, so `isspace()`
/// holds only for ASCII white space.
enum OpenSSH10_0 {
    static func acceptsConfiguredUser(_ name: [UInt8]) -> Bool {
        guard name.first != UInt8(ascii: "-") else { return false }
        let refused = Set("'`\";&<>|(){}".utf8)
        let space = Set(" \t\n\u{0B}\u{0C}\r".utf8)
        for (index, byte) in name.enumerated() {
            let next = index + 1 < name.count ? name[index + 1] : nil
            if refused.contains(byte) { return false }
            if space.contains(byte), next == UInt8(ascii: "-") { return false }
            if byte == UInt8(ascii: "\\"), next == nil { return false }
        }
        return true
    }
}

/// A small deterministic generator, so the random names are the same on
/// every run.
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
