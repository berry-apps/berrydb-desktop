import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryTunnel

/// Configuration files made for a test, in a folder of their own. Nothing
/// here reads the files of whoever runs the tests.
struct SSHConfigFixture {
    let home: URL
    var folder: URL { home.appendingPathComponent(".ssh") }
    var userFile: URL { folder.appendingPathComponent("config") }

    init(_ config: String = "") throws {
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("berry-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try write(config, to: "config")
    }

    @discardableResult
    func write(_ text: String, to name: String, mode: Int = 0o600) throws -> URL {
        let file = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
        return file
    }

    func files(system: URL? = nil, variables: [String: String] = [:]) -> SSHConfigFiles {
        let surroundings = SSHConfigReader.Surroundings(
            home: home.path, user: "local", userID: getuid(), hostName: "mac.example.com", variables: variables)
        return SSHConfigFiles(surroundings: surroundings, userFile: userFile.path, systemFile: system?.path)
    }

    func route(_ name: String) throws -> SSHConfigRoute { try files().route(to: name) }

    /// The message of what `route` throws, empty when it throws nothing.
    func problem(_ name: String) -> String {
        do {
            _ = try route(name)
            return ""
        } catch {
            return error.localizedDescription
        }
    }

    func remove() { try? FileManager.default.removeItem(at: home) }
}

@Suite("SSH config file")
struct SSHConfigFilesTests {
    @Test func aNameGivesAddressPortUserKeyAndJumpHosts() throws {
        let fixture = try SSHConfigFixture()
        defer { fixture.remove() }
        let key = try fixture.write("key", to: "db key")
        try fixture.write(
            """
            # The first value wins.
            Host db prod-db
                HostName = 10.0.0.7
                Port 2222
                User "ops"
                IdentityFile "~/.ssh/db key"
                ProxyJump edge
            Host edge
                HostName edge.example.com
            Host *
                User everyone
                Port 22
            """, to: "config")

        let route = try fixture.route("db")

        #expect(route.server.host == "10.0.0.7")
        #expect(route.server.port == 2222)
        #expect(route.server.username == "ops")
        #expect(route.server.keyPath == key.path)
        #expect(!route.server.isUsualKey)
        #expect(route.jumpHosts.map(\.host) == ["edge.example.com"])
        #expect(route.jumpHosts.map(\.username) == ["everyone"])
        #expect(route.jumpHosts.map(\.port) == [22])
        #expect(route.unused.isEmpty)
        #expect(try fixture.files().names() == ["db", "prod-db", "edge"])
    }

    /// ssh signs in to the last server of the list through the others, and
    /// the last one's own `ProxyJump` does not count then.
    @Test func aListOfJumpHostsKeepsItsOrderAndItsOwnValues() throws {
        let fixture = try SSHConfigFixture(
            """
            Host db
                HostName 10.0.0.7
                ProxyJump one@edge:2200,ssh://inner:2300
            Host inner
                HostName inner.example.com
                User relay
                ProxyJump unused
            Host edge
                HostName edge.example.com
                User nobody
                Port 1
            """)
        defer { fixture.remove() }

        let jumps = try fixture.route("db").jumpHosts

        #expect(jumps.map(\.host) == ["edge.example.com", "inner.example.com"])
        #expect(jumps.map(\.username) == ["one", "relay"])
        #expect(jumps.map(\.port) == [2200, 2300])
    }

    @Test func jumpHostsThatLeadToEachOtherAreRefused() throws {
        let fixture = try SSHConfigFixture("Host a\n ProxyJump b\nHost b\n ProxyJump a\n")
        defer { fixture.remove() }
        #expect(fixture.problem("a").contains("in a circle"))
    }

    @Test func aProxyCommandIsNeverRunAndStopsTheConnection() throws {
        let fixture = try SSHConfigFixture()
        defer { fixture.remove() }
        let mark = fixture.home.appendingPathComponent("mark")
        try fixture.write(
            """
            Host db
                ProxyCommand /usr/bin/touch \(mark.path)
            Host direct
                ProxyCommand none
                ProxyJump edge
            Host jumped
                ProxyJump edge
                ProxyCommand /usr/bin/touch \(mark.path)
            Host edge
                HostName edge.example.com
            """, to: "config")

        let problem = fixture.problem("db")
        #expect(problem.contains("config line 2"))
        #expect(problem.contains("ProxyJump"))
        // Whichever of the two comes first counts.
        #expect(try fixture.route("direct").jumpHosts.isEmpty)
        #expect(try fixture.route("jumped").jumpHosts.count == 1)
        #expect(!FileManager.default.fileExists(atPath: mark.path))
    }

    @Test func aProxyCommandOfAJumpHostStopsTheConnectionToo() throws {
        let fixture = try SSHConfigFixture("Host db\n ProxyJump edge\nHost edge\n ProxyCommand nc %h %p\n")
        defer { fixture.remove() }
        #expect(fixture.problem("db").contains("config line 4"))
    }

    /// A condition that takes a program matters only where a setting below it
    /// would count.
    @Test func aMatchThatNeedsAProgramStopsOnlyWhatItDecides() throws {
        let fixture = try SSHConfigFixture()
        defer { fixture.remove() }
        let mark = fixture.home.appendingPathComponent("mark")
        try fixture.write(
            """
            Host settled
                HostName 10.0.0.1
            Match originalhost settled,open exec "/usr/bin/touch \(mark.path)"
                HostName 10.0.0.2
            Match originalhost other exec "/usr/bin/touch \(mark.path)"
                User never
            Host open other-name
                Port 2222
            """, to: "config")

        #expect(try fixture.route("settled").server.host == "10.0.0.1")
        #expect(try fixture.route("other-name").server.port == 2222)
        #expect(fixture.problem("open").contains("config line 4"))
        #expect(fixture.problem("open").contains("Match exec"))
        #expect(try fixture.files().names() == ["settled", "open", "other-name"])
        #expect(!FileManager.default.fileExists(atPath: mark.path))
    }

    @Test func aNameNoLongerInTheFileIsAnErrorAndNotAnAddress() throws {
        let fixture = try SSHConfigFixture("Host db\n HostName 10.0.0.7\nHost *\n User ops\n")
        defer { fixture.remove() }
        #expect(fixture.problem("old-db").contains("no host named old-db"))
        try fixture.write("Host old-*\n HostName 10.0.0.8\n", to: "config")
        #expect(try fixture.route("old-db").server.host == "10.0.0.8")
    }

    /// ssh_config(5): a file that others can write is refused, also one that
    /// is included.
    @Test func aFileOthersCanChangeIsRefused() throws {
        let fixture = try SSHConfigFixture("Host db\n HostName 10.0.0.7\n")
        defer { fixture.remove() }
        try fixture.write("Host db\n HostName 10.0.0.7\n", to: "config", mode: 0o620)
        #expect(fixture.problem("db").contains("other users"))
        try fixture.write("Include more\nHost db\n HostName 10.0.0.7\n", to: "config")
        try fixture.write("Host db\n User ops\n", to: "more", mode: 0o602)
        let problem = fixture.problem("db")
        #expect(problem.contains("other users"))
        #expect(problem.contains("more"))
    }

    @Test func aFileThatMayNotBeReadIsNamed() throws {
        let fixture = try SSHConfigFixture()
        defer { fixture.remove() }
        let file = try fixture.write("Host db\n HostName 10.0.0.7\n", to: "config", mode: 0o000)
        do {
            _ = try fixture.route("db")
            Issue.record("a file without read permission gave a route")
        } catch let problem as SSHConfigProblem {
            #expect(problem.unreadable == file.path)
        }
    }

    @Test func settingsThatAreNotUsedAreListedWithTheirPlace() throws {
        let fixture = try SSHConfigFixture(
            """
            Host db
                HostName 10.0.0.7
                Compression yes
                SendEnv LANG
                IdentitiesOnly yes
            Host other
                PKCS11Provider /usr/lib/token.dylib
            Host *
                KnownHostsCommand /usr/bin/true
                compression no
            """)
        defer { fixture.remove() }

        let unused = try fixture.route("db").unused

        #expect(unused.map(\.keyword) == ["Compression", "KnownHostsCommand"])
        #expect(unused.map(\.line) == [3, 9])
        #expect(unused.map(\.value) == ["yes", "/usr/bin/true"])
    }

    @Test func aCanonicalizedNameIsRefusedUnlessTheAddressIsGiven() throws {
        let fixture = try SSHConfigFixture("CanonicalizeHostname yes\nHost db\n User ops\n")
        defer { fixture.remove() }
        #expect(fixture.problem("db").contains("CanonicalizeHostname"))
        #expect(try fixture.files().route(to: "db", host: "10.0.0.7").server.host == "10.0.0.7")
    }

    @Test func aFileThatIncludesItselfEnds() throws {
        let fixture = try SSHConfigFixture("Include config\nInclude config\nHost db\n HostName 10.0.0.7\n")
        defer { fixture.remove() }
        #expect(fixture.problem("db").contains("include each other"))
    }

    @Test func mistakesNameTheirLine() throws {
        let fixture = try SSHConfigFixture()
        defer { fixture.remove() }
        let mistakes: [(text: String, words: String)] = [
            ("Host db\n Port 70000\n", "line 2: the port 70000"),
            ("Host db\n HostName \"10.0.0.7\n", "line 2: a quote is not closed"),
            ("Host db\n User\n", "line 2: a value is missing"),
            ("Host db\nMatch host\n", "line 2: Match host has no value"),
            ("Host db\n ProxyJump a,,b\n", "line 2: ProxyJump"),
            ("Host db\n IdentityFile ${BERRY_UNSET}/id\n", "BERRY_UNSET"),
            ("Host db\n IdentityFile %C\n", "% sign"),
            ("Host db\n IdentityFile keys/id\n", "whole path"),
            ("Host db\n IdentityFile ~other/id\n", "another user"),
        ]
        for mistake in mistakes {
            try fixture.write(mistake.text, to: "config")
            let problem = fixture.problem("db")
            #expect(problem.contains(mistake.words), "\(mistake.text) gave \(problem)")
        }
    }

    @Test func tokensAndVariablesOfAKeyPathAreFilledIn() throws {
        let fixture = try SSHConfigFixture("Host db\n HostName DB.Example.com\n User ops\n Port 2222\n"
            + " IdentityFile ${KEYS}/%n-%h-%r-%p-%u-%L-%l-%%\n")
        defer { fixture.remove() }
        let route = try fixture.files(variables: ["KEYS": "/keys"]).route(to: "db")
        #expect(route.server.keyPath == "/keys/db-db.example.com-ops-2222-local-mac-mac.example.com-%")
    }

    /// The first key file that exists is used; without one the first named
    /// stays, so that the error names it.
    @Test func theFirstKeyFileThatExistsIsUsed() throws {
        let fixture = try SSHConfigFixture()
        defer { fixture.remove() }
        try fixture.write(
            """
            Host none
                IdentityFile none
            Host missing
                IdentityFile ~/.ssh/first
                IdentityFile ~/.ssh/second
            Host db
                IdentityFile ~/.ssh/first
                IdentityFile ~/.ssh/third
                IdentityFile ~/.ssh/fourth
            Host usual
                User ops
            """, to: "config")
        try fixture.write("key", to: "third")
        try fixture.write("key", to: "fourth")
        let folder = fixture.folder.path

        #expect(try fixture.route("none").server.keyPath == nil)
        #expect(try fixture.route("missing").server.keyPath == "\(folder)/first")
        #expect(try fixture.route("db").server.keyPath == "\(folder)/third")
        #expect(try fixture.route("db").server.otherKeys == ["\(folder)/fourth"])
        #expect(try fixture.route("usual").server.keyPath == nil)
        try fixture.write("key", to: "id_ed25519")
        let usual = try fixture.route("usual").server
        #expect(usual.keyPath == "\(folder)/id_ed25519")
        #expect(usual.isUsualKey)
    }

    // MARK: - What the tunnel gets

    @Test func typedValuesCountInPlaceOfTheFiles() throws {
        let fixture = try SSHConfigFixture(
            """
            Host db
                HostName 10.0.0.7
                User ops
                Port 2222
                IdentityFile /keys/db
                ProxyJump edge
            Host edge
                HostName edge.example.com
                IdentityFile /keys/db
            Match user root
                Port 9999
            """)
        defer { fixture.remove() }
        let files = fixture.files()

        let linked = try files.resolved(SSHConfig(
            host: "", port: 0, username: "", keyPassphrase: "phrase", acceptsNewHostKeys: true, configHost: "db"))
        #expect(linked.host == "10.0.0.7")
        #expect(linked.port == 2222)
        #expect(linked.username == "ops")
        #expect(linked.privateKeyPath == "/keys/db")
        #expect(linked.acceptsNewHostKeys)
        #expect(linked.configHost == "db")
        #expect(linked.jumpHosts.map(\.host) == ["edge.example.com"])
        // The same file is opened with the same passphrase.
        #expect(linked.jumpHosts.map(\.keyPassphrase) == ["phrase"])

        let own = SSHJumpHost(host: "own.example.com", port: 22, username: "me", password: "p")
        let typed = try files.resolved(SSHConfig(
            host: "10.0.0.9", port: 23, username: "root", privateKeyPath: "/keys/own", jumpHosts: [own],
            configHost: "db"))
        #expect(typed.host == "10.0.0.9")
        #expect(typed.port == 23)
        #expect(typed.username == "root")
        #expect(typed.privateKeyPath == "/keys/own")
        #expect(typed.jumpHosts.map(\.host) == ["own.example.com"])
    }

    /// A password does not take part in choosing among the usual keys: ssh
    /// would try them, BerryDB signs in with what the person entered.
    @Test func aPasswordIsUsedWhereTheFileNamesNoKey() throws {
        let fixture = try SSHConfigFixture("Host db\n HostName 10.0.0.7\nHost keyed\n IdentityFile /keys/db\n")
        defer { fixture.remove() }
        try fixture.write("key", to: "id_rsa")
        func signIn(_ name: String, password: String? = nil, keyPath: String? = nil) throws -> SSHConfig {
            let ssh = SSHConfig(
                host: "", port: 0, username: "", password: password, privateKeyPath: keyPath, configHost: name,
                passwordServer: "local@10.0.0.7:22")
            return try fixture.files().resolved(ssh)
        }
        let usual = fixture.folder.appendingPathComponent("id_rsa").path
        #expect(try signIn("db").privateKeyPath == usual)
        #expect(try signIn("db").isUsualKey)
        #expect(try signIn("db", password: "p").privateKeyPath == nil)
        #expect(try signIn("keyed", password: "p").privateKeyPath == "/keys/db")
        // Named by the file or the person, a key that is refused is an error.
        #expect(try !signIn("keyed").isUsualKey)
        #expect(try !signIn("db", keyPath: usual).isUsualKey)
    }

    /// A saved password goes to the server and user it was saved for and to
    /// nobody else the file names. One entered by hand has its server in the
    /// connection itself.
    @Test func aSavedPasswordStaysWithTheAddressItWasSavedFor() throws {
        let fixture = try SSHConfigFixture("Host db\n HostName bastion-a\n User ops\n")
        defer { fixture.remove() }
        func signIn(savedFor server: String?, name: String? = "db", username: String = "") throws -> SSHConfig {
            let ssh = SSHConfig(
                host: name == nil ? "bastion-a" : "", port: name == nil ? 22 : 0,
                username: name == nil ? "ops" : username, password: "p", keyPassphrase: "phrase", configHost: name,
                passwordServer: server)
            return try fixture.files().resolved(ssh)
        }
        let saved = "ops@bastion-a:22"
        #expect(try signIn(savedFor: saved).password == "p")
        #expect(try signIn(savedFor: saved, username: "root").password == nil)
        // Saved before connections noted the server.
        #expect(try signIn(savedFor: nil).password == nil)
        #expect(try signIn(savedFor: nil, name: nil).password == "p")

        for other in ["HostName bastion-b\n User ops", "HostName bastion-a\n User root",
                      "HostName bastion-a\n User ops\n Port 2222"] {
            try fixture.write("Host db\n \(other)\n", to: "config")
            let moved = try signIn(savedFor: saved)
            #expect(moved.password == nil)
            // It only opens the key file, on this Mac.
            #expect(moved.keyPassphrase == "phrase")
        }
        try fixture.write("Host db\n HostName bastion-a\n User ops\n Compression yes\n", to: "config")
        #expect(try signIn(savedFor: saved).password == "p")
    }

    /// Two connections share an SSH connection only when they follow the same
    /// name: the route signs in again with what the name stands for then.
    @Test func theNameIsPartOfWhatConnectionsShare() {
        let store = KnownHostsStore(fileURL: URL(fileURLWithPath: "/tmp/berry-no-such-store"))
        func key(_ name: String?) -> SSHRouteRegistry.Key {
            SSHRouteRegistry.Key(
                SSHConfig(host: "10.0.0.7", username: "ops", password: "p", configHost: name), knownHosts: store)
        }
        #expect(key("db") == key("db"))
        #expect(key("db") != key("other"))
        #expect(key("db") != key(nil))
    }
}

/// The same files read by the ssh of this Mac. Every path is absolute and no
/// condition runs a program, so ssh reads nothing but the test's folder.
@Suite("SSH config file against ssh -G", .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh")))
struct SSHConfigOracleTests {
    /// What `ssh -G` prints for `name`, each keyword with its values.
    private func resolved(_ name: String, by fixture: SSHConfigFixture) throws -> [String: [String]] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-G", "-F", fixture.userFile.path, name]
        process.currentDirectoryURL = fixture.home
        process.environment = ["HOME": fixture.home.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "ssh -G \(name)")
        var values: [String: [String]] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2 else { continue }
            values[String(parts[0]), default: []].append(String(parts[1]))
        }
        return values
    }

    private func compare(_ names: [String], _ fixture: SSHConfigFixture) throws {
        for name in names {
            let expected = try resolved(name, by: fixture)
            let server = try fixture.route(name).server
            #expect([server.host] == expected["hostname"], "host of \(name)")
            #expect(["\(server.port)"] == expected["port"], "port of \(name)")
            #expect([server.username] == expected["user"], "user of \(name)")
            if let key = server.keyPath { #expect(key == expected["identityfile"]?.first, "key of \(name)") }
        }
    }

    @Test func patternsNegationAndTheFirstValue() throws {
        let fixture = try SSHConfigFixture(
            """
            Host web-?? !web-03 web-*.example.com
                Port 2201
                User web
            Host web-* !web-03
                Port=2202
                HostName %h.internal
            Host = "quoted name" web-03 # a comment
                HostName 10.0.0.3
                Port 2203
            Host db-1
                Port 2204
            Host !db-* *
                User nobody
            Host *
                User last
                IdentityFile /keys/a\\ b
                IdentityFile "/keys/second"
                Port 2299
            """)
        defer { fixture.remove() }
        try compare(["web-01", "web-03", "web-1", "web-10.example.com", "db-1"], fixture)
    }

    @Test func includesWithPatternsAndTheirDepth() throws {
        let fixture = try SSHConfigFixture()
        defer { fixture.remove() }
        let folder = fixture.folder.path
        try fixture.write(
            """
            Include \(folder)/conf.d/*.conf \(folder)/missing
            Host in
                Include \(folder)/inside
                Port 2210
            Host out
                HostName out.example.com
                User out
            Host *
                User fallback
            """, to: "config")
        try fixture.write("Host in\n HostName 10.0.1.1\nHost second\n Port 2211\n User b\n", to: "conf.d/10.conf")
        try fixture.write("Host second\n Port 2212\n HostName 10.0.1.2\n User late\n", to: "conf.d/20.conf")
        try fixture.write("User inside\nHost out\n Port 1\nHost in\n IdentityFile /keys/inside\n", to: "inside")
        try compare(["in", "out", "second"], fixture)
        // A block that starts in an included file ends with it.
        #expect(try fixture.route("in").server.port == 2210)
        #expect(try fixture.route("out").server.port == 22)
    }

    @Test func matchBlocksThatNeedNoProgram() throws {
        let fixture = try SSHConfigFixture(
            """
            Host tagged
                Tag blue
                HostName Tagged.Example.com
            Match tagged blue,green
                Port 2221
            Match host tagged.example.com user *,!root
                User matched
            Match originalhost alias,other
                HostName 10.0.2.1
            Match host 10.0.2.*,!10.0.2.9
                Port 2222
            Match !host 10.0.2.* originalhost plain
                Port 2223
            Match final host plain.internal
                IdentityFile /keys/final
            Host plain
                HostName plain.internal
            Match all
                Port 2224
                User all
            """)
        defer { fixture.remove() }
        try compare(["tagged", "alias", "other", "plain"], fixture)
        #expect(try fixture.route("tagged").server.username == "matched")
        #expect(try fixture.route("plain").server.keyPath == "/keys/final")
    }
}

/// Where a tunnel finds the files is one setting for the process, so these
/// run one after another.
@Suite("SSH tunnel to a host of the SSH config file", .serialized)
struct SSHConfigTunnelTests {
    private func open(
        _ ssh: SSHConfig, _ knownHosts: KnownHostsStore, isAttended: Bool = true
    ) async throws -> SSHTunnel {
        try await SSHTunnel.open(
            ssh, targetHost: "db.internal", targetPort: 5432, knownHosts: knownHosts, isAttended: isAttended)
    }

    private func savedAddress(of server: LoopbackSSHServer) -> String {
        SSHSecretNeeded.address(username: LoopbackSSHServer.username, host: "127.0.0.1", port: server.port)
    }

    /// Neither a window nor a coding agent signs in with the password after
    /// the file was changed, although the new server is trusted.
    @Test func aPinnedServerThatTheFileNamesNowGetsNoSavedPassword() async throws {
        let (first, second) = (try await LoopbackSSHServer.start(), try await LoopbackSSHServer.start())
        defer {
            Task {
                await first.close()
                await second.close()
            }
        }
        func config(_ server: LoopbackSSHServer) -> String {
            "Host db\n HostName 127.0.0.1\n Port \(server.port)\n User \(LoopbackSSHServer.username)\n"
        }
        let fixture = try SSHConfigFixture(config(first))
        defer { fixture.remove() }
        let files = fixture.files()
        SSHConfigFiles.read { files }
        defer { SSHConfigFiles.read { .standard } }
        let knownHosts = makeIsolatedKnownHosts()
        func saved(for server: LoopbackSSHServer) -> SSHConfig {
            SSHConfig(
                host: "", port: 0, username: "", password: LoopbackSSHServer.password, acceptsNewHostKeys: true,
                configHost: "db", passwordServer: savedAddress(of: server))
        }
        await (try await open(saved(for: first), knownHosts)).close()
        try fixture.write(config(second), to: "config")
        await (try await open(saved(for: second), knownHosts)).close()
        let before = second.signInRequests

        for isAttended in [true, false] {
            do {
                await (try await open(saved(for: first), knownHosts, isAttended: isAttended)).close()
                Issue.record("the password of another server was sent")
            } catch let needed as SSHSecretNeeded {
                #expect(needed.server == savedAddress(of: second))
                #expect(needed.withheldPassword == .savedFor(savedAddress(of: first)))
            }
        }
        #expect(second.signInRequests == before)
    }

    @Test func aNameIsEnoughAndAnEditCountsAtTheNextConnection() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let fixture = try SSHConfigFixture(
            "Host db\n HostName 127.0.0.1\n Port \(server.port)\n User \(LoopbackSSHServer.username)\n")
        defer { fixture.remove() }
        let files = fixture.files()
        SSHConfigFiles.read { files }
        defer { SSHConfigFiles.read { .standard } }
        let knownHosts = makeIsolatedKnownHosts()
        let ssh = SSHConfig(
            host: "", port: 0, username: "", password: LoopbackSSHServer.password, acceptsNewHostKeys: true,
            configHost: "db", passwordServer: savedAddress(of: server))

        let tunnel = try await open(ssh, knownHosts)
        #expect(knownHosts.storedFingerprint(host: "127.0.0.1", port: server.port) != nil)
        await tunnel.close()

        try fixture.write("Host renamed\n HostName 127.0.0.1\n", to: "config")
        do {
            let second = try await open(ssh, knownHosts)
            await second.close()
            Issue.record("a name that is no longer in the file was connected to")
        } catch {
            #expect("\(error)".contains("no host named db"))
        }
    }

    /// A revoked or changed key is refused for the address the name stands
    /// for, as for one that was typed.
    @Test func theHostKeyOfTheAddressIsChecked() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let fixture = try SSHConfigFixture(
            "Host db\n HostName 127.0.0.1\n Port \(server.port)\n User \(LoopbackSSHServer.username)\n"
                + " StrictHostKeyChecking no\n UserKnownHostsFile /dev/null\n")
        defer { fixture.remove() }
        let files = fixture.files()
        SSHConfigFiles.read { files }
        defer { SSHConfigFiles.read { .standard } }
        let knownHosts = makeIsolatedKnownHosts()
        let ssh = SSHConfig(
            host: "", port: 0, username: "", password: LoopbackSSHServer.password, configHost: "db",
            passwordServer: savedAddress(of: server))

        do {
            let tunnel = try await open(ssh, knownHosts)
            await tunnel.close()
            Issue.record("a server nobody trusted was signed in to")
        } catch let error as DriverError {
            guard case .sshHostKeyUnknown = error else {
                Issue.record("expected the question about a new server, got \(error)")
                return
            }
        }
        #expect(server.signInRequests == 0)
    }
}
