import BerrySSHSupervisorCore
import Foundation
import Testing

@Suite("SSH supervisor check options")
struct SupervisorCheckOptionsTests {
    @Test func argumentsRoundTrip() throws {
        let check = try #require(SupervisorCheck(alias: "hop15"))
        #expect(check.arguments == ["check", "--alias", "hop15"])
        #expect(SupervisorCheck(arguments: check.arguments) == check)
        #expect(check.sshArguments == ["ssh", "-G", "-F", "./config", "hop15"])
    }

    /// The alias is that of a server a route may have and nothing else, so
    /// no argument of the check reaches ssh as an option or another host.
    @Test(arguments: [
        "", "hop", "hop16", "hop01", "hop-1", "hop1 ", "hop\u{0661}", "-oProxyCommand=sh", "bastion", "hop1,hop2",
    ])
    func anAliasOutsideTheRouteIsRefused(alias: String) {
        #expect(SupervisorCheck(alias: alias) == nil)
        #expect(SupervisorCheck(arguments: ["check", "--alias", alias]) == nil)
    }

    @Test func anythingElseIsRefused() {
        #expect(SupervisorCheck(arguments: []) == nil)
        #expect(SupervisorCheck(arguments: ["check"]) == nil)
        #expect(SupervisorCheck(arguments: ["check", "--alias"]) == nil)
        #expect(SupervisorCheck(arguments: ["supervise", "--alias", "hop0"]) == nil)
        #expect(SupervisorCheck(arguments: ["check", "--alias", "hop0", "--alias", "hop1"]) == nil)
        // The ssh run and the file it reads are fixed.
        #expect(SupervisorCheck(arguments: ["check", "--alias", "hop0", "--ssh", "/bin/sh"]) == nil)
        #expect(SupervisorCheck(arguments: ["check", "--alias", "hop0", "--config", "/etc/ssh/ssh_config"]) == nil)
        #expect(SupervisorCheck(arguments: ["check", "--name", "hop0"]) == nil)
        // Neither mode reads the other's arguments.
        let supervise = SupervisorOptions(configPath: "./config", alias: "hop0", askpass: nil).arguments
        #expect(SupervisorCheck(arguments: supervise) == nil)
        #expect(SupervisorOptions(arguments: ["check", "--alias", "hop0"]) == nil)
    }

    @Test func sshGetsTheSupervisorsCleanEnvironment() {
        let environment = SupervisorEnvironment.clean(from: [
            "PATH": "/opt/homebrew/bin", "HOME": "/h", "TMPDIR": "/t/", "SSH_AUTH_SOCK": "/s", "DYLD_INSERT_LIBRARIES": "x",
        ])
        #expect(environment == ["PATH": "/usr/bin:/bin", "SHELL": "/bin/sh", "HOME": "/h", "TMPDIR": "/t/"])
        #expect(SupervisorEnvironment.clean(from: [:]) == ["PATH": "/usr/bin:/bin", "SHELL": "/bin/sh"])
    }

    /// ssh reads its character classes from these variables; without them
    /// it runs in the C locale, which the user name check of
    /// `SystemSSHConfig.username` assumes.
    @Test func sshGetsNoLocaleVariable() {
        let environment = SupervisorEnvironment.clean(from: [
            "HOME": "/h", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8", "LC_CTYPE": "UTF-8",
            "LC_MESSAGES": "en_US.UTF-8",
        ])
        #expect(environment.keys.filter { $0 == "LANG" || $0.hasPrefix("LC_") }.isEmpty, "\(environment)")
    }
}

/// The built supervisor run with `check`, in a folder holding a config, as
/// the release workflow runs the signed one inside the App Sandbox.
@Suite(
    "SSH supervisor check",
    .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh"), "/usr/bin/ssh is not installed"))
struct SupervisorCheckTests {
    struct Result {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    /// Runs `check --alias <alias>` in a new folder holding `config`, with
    /// the variables an app would pass and one ssh must not get.
    private func check(_ config: String?, alias: String = "hop1", arguments: [String]? = nil) throws -> (Result, URL) {
        let directory = URL(fileURLWithPath: "/tmp/bsc-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let config {
            try config.write(to: directory.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        }
        let process = Process()
        process.executableURL = SupervisorLifecycleTests.binary
        process.arguments = arguments ?? ["check", "--alias", alias]
        process.currentDirectoryURL = directory
        process.environment = [
            "PATH": "/opt/homebrew/bin:/usr/bin:/bin", "HOME": directory.path, "TMPDIR": directory.path,
            "BERRYDB_TEST_APP_ONLY": "1",
        ]
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let stdout = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let stderr = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (Result(status: process.terminationStatus, stdout: stdout, stderr: stderr), directory)
    }

    @Test func itPrintsWhatSSHResolvesForTheAlias() throws {
        let (result, directory) = try check("""
            Host hop0
              HostName edge.example.com
            Host hop1
              HostName "db.example.com"
              Port 2222
              User "deploy"
              HostKeyAlias hop1
              ProxyJump hop0
              IdentityAgent "./a1"

            """)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(result.status == 0, "\(result.stderr)")
        let lines = result.stdout.split(separator: "\n").map(String.init)
        for line in [
            "hostname db.example.com", "port 2222", "user deploy", "hostkeyalias hop1", "proxyjump hop0",
            "identityagent ./a1",
        ] {
            #expect(lines.contains(line), "\(line)")
        }
    }

    /// ssh runs with the supervisor's clean environment, which a `Match
    /// exec` command, run by `ssh -G` as by any ssh, records.
    @Test func sshRunsWithTheCleanEnvironmentInTheWorkingFolder() throws {
        let (result, directory) = try check("""
            Match exec "env > env.txt"
              User recorded
            Host hop1
              HostName db.example.com

            """)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(result.status == 0, "\(result.stderr)")
        let recorded = try String(contentsOf: directory.appendingPathComponent("env.txt"), encoding: .utf8)
        #expect(recorded.contains("PATH=/usr/bin:/bin\n"))
        #expect(recorded.contains("SHELL=/bin/sh\n"))
        #expect(recorded.contains("HOME=\(directory.path)\n"))
        #expect(!recorded.contains("BERRYDB_TEST_APP_ONLY"))
    }

    @Test func aConfigSSHRejectsFailsWithSSHsStatusAndError() throws {
        let (result, directory) = try check("Host hop1\n  NoSuchOption yes\n")
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(result.status == 255)
        #expect(result.stderr.lowercased().contains("bad configuration option: nosuchoption"))
        #expect(result.stdout.isEmpty)
    }

    @Test func aMissingConfigFails() throws {
        let (result, directory) = try check(nil)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(result.status == 255)
        #expect(result.stderr.contains("config"))
    }

    @Test func otherArgumentsAreRefusedWithoutRunningSSH() throws {
        let (result, directory) = try check(
            "Match exec \"touch ran\"\n", arguments: ["check", "--alias", "-oProxyCommand=sh"])
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(result.status == SupervisorExit.usage)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("ran").path))
    }
}
