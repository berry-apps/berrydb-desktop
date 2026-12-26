import BerryStore
import Foundation
import Testing

@testable import BerryTunnel
@testable import BerryUI

@MainActor
@Suite("SSH config file in the app")
struct SSHConfigAccessTests {
    private let home: URL
    private let defaults: UserDefaults

    init() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("berry-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        defaults = try #require(UserDefaults(suiteName: "berry-config-\(UUID().uuidString)"))
    }

    private func files(_ config: String) throws -> SSHConfigFiles {
        let file = home.appendingPathComponent(".ssh/config")
        try Data(config.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let surroundings = SSHConfigReader.Surroundings(
            home: home.path, user: "local", userID: getuid(), hostName: "mac", variables: [:])
        return SSHConfigFiles(surroundings: surroundings, userFile: file.path, systemFile: nil)
    }

    private func profile(_ name: String?) -> ConnectionProfile {
        ConnectionProfile(driverID: "postgres", name: "P", sshEnabled: true, sshConfigHost: name)
    }

    /// In the sandbox the files are out of reach until the person chose the
    /// folder, and the error says which.
    @Test func aSandboxedAppAsksForTheFolder() throws {
        #expect(!SSHConfigAccess.isAllowed(in: defaults))
        do {
            _ = try SSHConfigAccess.files(in: defaults, isSandboxed: true)
            Issue.record("a sandboxed app read the folder without permission")
        } catch let problem as SSHConfigProblem {
            #expect(problem.unreadable == SSHConfigAccess.folder.path)
        }
        #expect(throws: Never.self) { _ = try SSHConfigAccess.files(in: defaults, isSandboxed: false) }
        // Another folder than the one ssh reads is of no use.
        #expect(try !SSHConfigAccess.use(home, in: defaults))
        #expect(!SSHConfigAccess.isAllowed(in: defaults))
    }

    @Test func whatALinkedConnectionCannotOpenIsNamed() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let key = home.appendingPathComponent(".ssh/db_key")
        let configuration = try files("Host db\n IdentityFile ~/.ssh/db_key\nHost open\n User ops\n")
        #expect(SSHConfigAccess.missing(for: profile(nil), readable: { configuration }) == nil)
        #expect(SSHConfigAccess.missing(for: profile("open"), readable: { configuration }) == nil)
        #expect(SSHConfigAccess.missing(for: profile("db"), readable: { configuration }) == .key(key.path))
        // A key chosen for the connection is used in place of the file's.
        var chosen = profile("db")
        chosen.sshKeyPath = "/keys/own"
        #expect(SSHConfigAccess.missing(for: chosen, readable: { configuration }) == nil)
        try Data("key".utf8).write(to: key)
        #expect(SSHConfigAccess.missing(for: profile("db"), readable: { configuration }) == nil)
        let refused = SSHConfigProblem(message: "no permission", unreadable: "/folder")
        #expect(
            SSHConfigAccess.missing(for: profile("db"), readable: { throw refused })
                == .folder(SSHConfigAccess.folder.path))
    }

    @Test func theSheetShowsWhatTheNameStandsForOrWhyItCannot() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let configuration = try files("Host db\n HostName fd00::7\n User ops\nHost blocked\n ProxyCommand nc %h %p\n")
        func lookup(_ name: String, _ typed: SSHConfigTyped = SSHConfigTyped()) -> SSHConfigLookup {
            SSHConfigLookup(name: name, typed: typed, files: { configuration })
        }
        #expect(lookup("") == .none)
        let found = try #require(lookup("db").route)
        #expect(SSHConfigHostSection.address(of: found.server) == "ops@[fd00::7]:22")
        let typed = try #require(lookup("db", SSHConfigTyped(host: "10.0.0.9", port: 23)).route)
        #expect(SSHConfigHostSection.address(of: typed.server) == "ops@10.0.0.9:23")
        guard case .failed(let message) = lookup("blocked") else {
            Issue.record("a ProxyCommand was accepted")
            return
        }
        #expect(message.contains("ProxyCommand"))
    }
}
