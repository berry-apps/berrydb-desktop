import BerryDriverKit
import BerryDriverTestKit
import CFreeTDS
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// What each TLS mode asks of a server, against `TDSStubServer`. The driver
/// runs in `SQLServerProbe`, as in `SQLServerLostConnectionTests`.
@Suite("SQL Server encryption without a server", .serialized)
final class SQLServerEncryptionTests {
    typealias Step = SQLServerLostConnectionTests.Step

    /// The name of the server in the profile, where it is not 127.0.0.1.
    private static let host = "db.example.test"

    /// FreeTDS refuses a server that encrypts the login only under `require`
    /// from this release on, which is the one the app is built with
    /// (`scripts/build-native-libs.sh`).
    private static let refusesLoginOnly: Bool = {
        let version = String(cString: dbversion())
        return version.compare("freetds v1.6.6", options: .numeric) != .orderedAscending
    }()

    /// Whether the library has `deploy/freetds-routing.patch`, which one from
    /// Homebrew does not: the symbol the patch adds, in the library that
    /// `dbversion` belongs to.
    private static let refusesRouting: Bool = {
        var image = Dl_info()
        guard let version = dbversion(), dladdr(version, &image) != 0,
              let library = dlopen(image.dli_fname, RTLD_LAZY | RTLD_NOLOAD) else { return false }
        defer { dlclose(library) }
        return dlsym(library, "tds_refuses_routing") != nil
    }()

    private let authority: TestCertificateAuthority
    private let certPath: String
    private let keyPath: String

    init() throws {
        let ca = try TestCertificateAuthority()
        let issued = try ca.issue("server", subjectAltName: "DNS:\(Self.host),IP:127.0.0.1")
        authority = ca
        certPath = issued.certPath
        keyPath = issued.keyPath
    }

    deinit { authority.remove() }

    /// Signs in once and runs a statement, and gives what the driver said
    /// and how the logins reached the server.
    private func signIn(
        _ encryption: TDSStubServer.Encryption, _ settings: [String], environment: [String: String] = [:]
    ) async throws -> (open: Step?, arrivals: [TDSStubServer.Arrival]) {
        let stub = try TDSStubServer(encryption: encryption)
        defer { stub.stop() }
        let steps = settings + ["open=\(stub.port)", "run=SELECT 1"]
        let lines = try await SQLServerLostConnectionTests.run(steps, environment: environment)
        let open = lines.first { $0.name == "open" }
        // A session that is encrypted on one side only answers nothing.
        #expect(lines.last?.outcome == (open?.outcome == "ok" ? "ok" : "notConnected"), "\(lines)")
        return (open, stub.arrivals)
    }

    private func text(_ mode: TLSMode, name: String? = nil) -> String {
        DriverError.sqlServerEncryptionFailure(mode: mode, certificateName: name)
    }

    // MARK: - The level

    @Test(arguments: [(TLSMode.disable, TDSStubServer.Arrival.plain), (.prefer, .encrypted), (.require, .encrypted)])
    func aServerWithACertificate(mode: TLSMode, arrival: TDSStubServer.Arrival) async throws {
        let (open, arrivals) = try await signIn(.offered(certPath: certPath, keyPath: keyPath), ["tls=\(mode.rawValue)"])
        #expect(open == Step(name: "open", outcome: "ok", text: ""))
        #expect(arrivals == [arrival])
    }

    @Test(arguments: [TLSMode.disable, .prefer])
    func aServerWithoutEncryption(mode: TLSMode) async throws {
        let (open, arrivals) = try await signIn(.none, ["tls=\(mode.rawValue)"])
        #expect(open == Step(name: "open", outcome: "ok", text: ""))
        #expect(arrivals == [.plain])
    }

    /// The login, which has the password, is not sent.
    @Test(arguments: [TLSMode.require, .verifyCA, .verifyFull])
    func aServerWithoutEncryptionIsRefused(mode: TLSMode) async throws {
        let (open, arrivals) = try await signIn(.none, ["tls=\(mode.rawValue)", "ca=\(authority.caPath)"])
        let name = mode == .verifyFull ? "127.0.0.1" : nil
        #expect(open == Step(name: "open", outcome: "connectionFailed", text: text(mode, name: name)))
        #expect(arrivals.isEmpty)
    }

    @Test(.enabled(if: SQLServerEncryptionTests.refusesLoginOnly))
    func aServerThatEncryptsTheLoginOnlyIsRefusedUnderRequire() async throws {
        let (open, arrivals) = try await signIn(.loginOnly(certPath: certPath, keyPath: keyPath), ["tls=require"])
        #expect(open == Step(name: "open", outcome: "connectionFailed", text: text(.require)))
        #expect(arrivals.isEmpty)
    }

    @Test(.enabled(if: SQLServerEncryptionTests.refusesLoginOnly))
    func aServerThatEncryptsTheLoginOnlyIsTakenUnderPrefer() async throws {
        let (open, arrivals) = try await signIn(.loginOnly(certPath: certPath, keyPath: keyPath), ["tls=prefer"])
        #expect(open == Step(name: "open", outcome: "ok", text: ""))
        #expect(arrivals == [.loginEncrypted])
    }

    @Test func aServerThatInsistsIsNotReachedUnderOff() async throws {
        let forced = TDSStubServer.Encryption.forced(certPath: certPath, keyPath: keyPath)
        let refused = try await signIn(forced, ["tls=disable"])
        #expect(refused.open == Step(name: "open", outcome: "connectionFailed", text: text(.disable)))
        #expect(refused.arrivals.isEmpty)
        let taken = try await signIn(forced, ["tls=prefer"])
        #expect(taken.open?.outcome == "ok")
        #expect(taken.arrivals == [.encrypted])
    }

    /// "Prefer" goes on to the next level, "Require" has none.
    @Test func aServerThatHangsUpOnEncryption() async throws {
        let taken = try await signIn(.closedWhenAsked, ["tls=prefer"])
        #expect(taken.open == Step(name: "open", outcome: "ok", text: ""))
        #expect(taken.arrivals == [.plain])
        let refused = try await signIn(.closedWhenAsked, ["tls=require"])
        #expect(refused.open?.outcome == "connectionFailed")
        #expect(refused.arrivals.isEmpty)
    }

    /// Under "Prefer" the driver tries twice where the first attempt has no
    /// reason. A login the server refused has one.
    @Test func aRefusedLoginIsSentOnce() async throws {
        let encryption = TDSStubServer.Encryption.offered(certPath: certPath, keyPath: keyPath)
        let stub = try TDSStubServer(login: .refused, encryption: encryption)
        defer { stub.stop() }
        let lines = try await SQLServerLostConnectionTests.run(["tls=prefer", "open=\(stub.port)"])
        #expect(lines.last == Step(name: "open", outcome: "connectionFailed", text: TDSStubServer.refusal))
        #expect(stub.arrivals == [.encrypted])
    }

    // MARK: - The name of the server

    /// The login names the server of the profile, also where an SSH tunnel
    /// makes 127.0.0.1 the dialed host, encrypted or not.
    @Test(arguments: [TLSMode.disable, .prefer, .verifyFull])
    func theLoginNamesTheServerOfTheProfile(mode: TLSMode) async throws {
        let encryption = TDSStubServer.Encryption.offered(certPath: certPath, keyPath: keyPath)
        let settings = ["tls=\(mode.rawValue)", "ca=\(authority.caPath)"]
        for tunneledHost in [nil, Self.host] {
            let stub = try TDSStubServer(encryption: encryption)
            defer { stub.stop() }
            var steps = settings
            if let tunneledHost { steps.append("host=\(tunneledHost)") }
            steps.append("open=\(stub.port)")
            let lines = try await SQLServerLostConnectionTests.run(steps)
            #expect(lines.last == Step(name: "open", outcome: "ok", text: ""))
            #expect(stub.serverNames == [tunneledHost ?? "127.0.0.1"])
        }
    }

    // MARK: - The certificate

    /// Directly by address, and by the name of the profile where an SSH
    /// tunnel makes 127.0.0.1 the dialed host.
    @Test(arguments: [TLSMode.verifyCA, .verifyFull], [String?.none, "db.example.test"])
    func aCertificateOfTheAuthorityIsAccepted(mode: TLSMode, tunneledHost: String?) async throws {
        var settings = ["tls=\(mode.rawValue)", "ca=\(authority.caPath)"]
        if let tunneledHost { settings.append("host=\(tunneledHost)") }
        let (open, arrivals) = try await signIn(.offered(certPath: certPath, keyPath: keyPath), settings)
        #expect(open == Step(name: "open", outcome: "ok", text: ""))
        #expect(arrivals == [.encrypted])
    }

    /// The certificate lists 127.0.0.1, which a tunnel makes the dialed host,
    /// and must not pass for the server's name.
    @Test func aCertificateForAnotherHost() async throws {
        let other = "other.example.test"
        let offered = TDSStubServer.Encryption.offered(certPath: certPath, keyPath: keyPath)
        let settings = ["ca=\(authority.caPath)", "host=\(other)"]
        let refused = try await signIn(offered, ["tls=verifyFull"] + settings)
        #expect(refused.open == Step(name: "open", outcome: "connectionFailed", text: text(.verifyFull, name: other)))
        #expect(refused.arrivals.isEmpty)
        let taken = try await signIn(offered, ["tls=verifyCA"] + settings)
        #expect(taken.open?.outcome == "ok")
        #expect(taken.arrivals == [.encrypted])
    }

    @Test(arguments: [TLSMode.verifyCA, .verifyFull])
    func aCertificateOfAnotherAuthorityIsRefused(mode: TLSMode) async throws {
        let other = try TestCertificateAuthority()
        defer { other.remove() }
        let settings = ["tls=\(mode.rawValue)", "ca=\(other.caPath)", "host=\(Self.host)"]
        let (open, arrivals) = try await signIn(.offered(certPath: certPath, keyPath: keyPath), settings)
        let name = mode == .verifyFull ? Self.host : nil
        #expect(open == Step(name: "open", outcome: "connectionFailed", text: text(mode, name: name)))
        #expect(arrivals.isEmpty)
    }

    /// Without a CA file the roots of the keychain count, which do not hold
    /// the authority of this test.
    @Test func withoutACAFileTheKeychainDecides() async throws {
        let settings = ["tls=verifyFull", "host=\(Self.host)"]
        let (open, arrivals) = try await signIn(.offered(certPath: certPath, keyPath: keyPath), settings)
        #expect(open == Step(name: "open", outcome: "connectionFailed", text: text(.verifyFull, name: Self.host)))
        #expect(arrivals.isEmpty)
    }

    @Test func aCAFileWithoutACertificateIsNamed() async throws {
        let settings = ["tls=verifyFull", "ca=\(keyPath)"]
        let (open, arrivals) = try await signIn(.offered(certPath: certPath, keyPath: keyPath), settings)
        #expect(open?.outcome == "connectionFailed")
        #expect(open?.text.contains(keyPath) == true, "\(String(describing: open))")
        #expect(arrivals.isEmpty)
    }

    // MARK: - A server that names another address

    /// Signs in at a server that sends the login on to a second one. The
    /// first one gets one login, also under "Prefer", which has two levels to
    /// try. The second one is not even connected to.
    private func expectNotSentOn(_ settings: [String], certificate: (certPath: String, keyPath: String), arrival: TDSStubServer.Arrival) async throws {
        let encryption = TDSStubServer.Encryption.offered(certPath: certificate.certPath, keyPath: certificate.keyPath)
        let second = try TDSStubServer(encryption: encryption)
        defer { second.stop() }
        let first = try TDSStubServer(login: .sentOn(port: second.port), encryption: encryption)
        defer { first.stop() }
        let open = try await SQLServerLostConnectionTests.run(settings + ["open=\(first.port)"]).last
        let text = DriverError.sqlServerNamesAnotherAddress("127.0.0.1:\(second.port)")
        #expect(open == Step(name: "open", outcome: "connectionFailed", text: text))
        #expect(first.arrivals == [arrival])
        #expect(second.connections == 0)
    }

    /// Both servers have a certificate that every mode takes.
    @Test(.enabled(if: SQLServerEncryptionTests.refusesRouting), arguments: TLSMode.allCases)
    func aLoginIsNotSentOn(mode: TLSMode) async throws {
        try await expectNotSentOn(
            ["tls=\(mode.rawValue)", "ca=\(authority.caPath)"], certificate: (certPath, keyPath),
            arrival: mode == .disable ? .plain : .encrypted)
    }

    @Test(.enabled(if: SQLServerEncryptionTests.refusesRouting))
    func aLoginAtAKnownServerIsNotSentOn() async throws {
        let own = authority.asSelfSignedServer
        try await expectNotSentOn(["known=\(own.certPath)"], certificate: own, arrival: .encrypted)
    }

    // MARK: - A server that is remembered

    /// As SQL Server does without a certificate of its own. The name is not
    /// checked, since the certificate is the only root.
    @Test func aServerKnownByItsOwnCertificate() async throws {
        let other = try TestCertificateAuthority()
        defer { other.remove() }
        let own = authority.asSelfSignedServer
        let offered = TDSStubServer.Encryption.offered(certPath: own.certPath, keyPath: own.keyPath)
        let taken = try await signIn(offered, ["known=\(own.certPath)", "host=\(Self.host)"])
        #expect(taken.open == Step(name: "open", outcome: "ok", text: ""))
        #expect(taken.arrivals == [.encrypted])
        let refused = try await signIn(offered, ["known=\(other.caPath)", "host=\(Self.host)"])
        #expect(refused.open?.outcome == "connectionFailed")
        #expect(refused.arrivals.isEmpty)
    }

    @Test func theCertificateIsReadWithoutALogin() async throws {
        let own = authority.asSelfSignedServer
        for encryption in [TDSStubServer.Encryption.offered(certPath: own.certPath, keyPath: own.keyPath), .none] {
            let stub = try TDSStubServer(encryption: encryption)
            defer { stub.stop() }
            let config = ConnectionConfig(driver: .sqlserver, name: "db", host: "127.0.0.1", port: stub.port, username: "sa")
            let probe = try #require(ServerProbe(config))
            let offer = try await within { try await probe.offer() }
            let isEncrypted = if case .none = encryption { false } else { true }
            let certificate = ServerOffer.certificate(try TestCertificateAuthority.chain(own.certPath))
            #expect(offer == (isEncrypted ? certificate : .withoutTLS))
            #expect(stub.arrivals.isEmpty)
        }
    }

    // MARK: - Settings from elsewhere

    /// Neither a settings file of FreeTDS nor its variables change the
    /// server, the protocol or the encryption.
    @Test func settingsOutsideTheAppHaveNoEffect() async throws {
        let file = authority.directory + "/freetds.conf"
        let settings = "encryption = off\ntds version = 7.0\nhost = 127.0.0.1\nport = 1\n"
        try "[global]\n\(settings)[\(SQLServerTarget.section)]\n\(settings)"
            .write(toFile: file, atomically: true, encoding: .utf8)
        let environment = ["FREETDSCONF": file, "TDSVER": "7.0", "TDSHOST": "127.0.0.2", "TDSPORT": "1"]
        let offered = TDSStubServer.Encryption.offered(certPath: certPath, keyPath: keyPath)
        let (open, arrivals) = try await signIn(offered, ["tls=require"], environment: environment)
        #expect(open == Step(name: "open", outcome: "ok", text: ""))
        #expect(arrivals == [.encrypted])
    }
}

/// The settings file of a sign-in, without a server.
@Suite("SQL Server sign-in settings")
struct SQLServerTargetTests {
    private func config(
        host: String?, port: Int? = 1444, mode: TLSMode = .prefer, throughSSHTunnel: Bool = false, serverName: String? = nil
    ) -> ConnectionConfig {
        ConnectionConfig(
            driver: .sqlserver, name: "db", host: host, port: port, username: "berry", password: "not-a-password",
            tlsMode: mode, throughSSHTunnel: throughSSHTunnel, tlsServerName: serverName
        )
    }

    private func settings(_ config: ConnectionConfig, roots: String? = nil) throws -> [String] {
        let text = try SQLServerTarget(config).settings(trustRootsPath: roots)
        return text.split(separator: "\n").map(String.init)
    }

    @Test func onlyTheServerIsWrittenWithoutACheck() throws {
        let section = "[\(SQLServerTarget.section)]"
        let named = [section, "host = db.example.test", "port = 1444", "asa database = db.example.test"]
        #expect(try settings(config(host: "db.example.test")) == named)
        let address = [section, "host = ::1", "port = 1433", "asa database = ::1"]
        #expect(try settings(config(host: "[::1]", port: nil)) == address)
        let tunneled = config(host: "127.0.0.1", throughSSHTunnel: true, serverName: "db.example.test")
        let dialed = [section, "host = 127.0.0.1", "port = 1444", "asa database = db.example.test"]
        #expect(try settings(tunneled) == dialed)
        // One more than a label of a host name can have.
        #expect(SQLServerTarget.section.count == 64)
    }

    @Test func theCheckNamesTheServerOfTheProfile() throws {
        let tunneled = config(host: "127.0.0.1", mode: .verifyFull, throughSSHTunnel: true, serverName: "db.example.test")
        let full = try settings(tunneled, roots: "/tmp/roots.pem")
        #expect(Array(full.suffix(3)) == [
            "ca file = /tmp/roots.pem", "check certificate hostname = yes", "certificate hostname = db.example.test",
        ])
        let authorityOnly = try settings(config(host: "10.0.0.5", mode: .verifyCA), roots: "/tmp/roots.pem")
        #expect(Array(authorityOnly.suffix(2)) == ["ca file = /tmp/roots.pem", "check certificate hostname = no"])
    }

    @Test func aTunnelNeedsTheNameToCheck() {
        let tunneled = config(host: "127.0.0.1", mode: .verifyFull, throughSSHTunnel: true)
        #expect(throws: DriverError.self) { try SQLServerTarget(tunneled) }
        #expect(throws: DriverError.self) { try SQLServerTarget(config(host: nil)) }
        #expect(throws: DriverError.self) { try SQLServerTarget(config(host: "")) }
    }

    @Test(arguments: [
        "db\nencryption = off", "db\r", "db;x", "db#x", "[global]\nhost = db", "db  x", " db", "db\u{0}", "db\u{2028}x",
        String(repeating: "d", count: 250),
    ])
    func aHostThatWouldBeReadAsAnotherOneIsRefused(host: String) {
        #expect(throws: DriverError.self) { try settings(config(host: host)) }
    }

    @Test func theTextsNameWhatToChoose() {
        let texts = TLSMode.allCases.map { DriverError.sqlServerEncryptionFailure(mode: $0, certificateName: "db.example.test") }
        #expect(Set(texts).count == TLSMode.allCases.count)
        // The way on for a certificate that no file can vouch for.
        for mode in [TLSMode.verifyCA, .verifyFull] {
            let text = DriverError.sqlServerEncryptionFailure(mode: mode, certificateName: nil)
            #expect(text.hasSuffix(DriverError.sqlServerOwnCertificate))
        }
    }

    /// Only where DB-Library knows no reason is one offered.
    @Test func aReasonOfTheLibraryIsKept() throws {
        let off = try SQLServerTarget(config(host: "db.example.test", mode: .disable))
        let require = try SQLServerTarget(config(host: "db.example.test", mode: .require))
        let hangUp = SQLServerErrorBox.LoginFailure(text: "Unexpected EOF from the server", code: SYBESEOF)
        #expect(off.message(for: hangUp) == DriverError.sqlServerEncryptionFailure(mode: .disable, certificateName: nil))
        #expect(require.message(for: hangUp) == hangUp.text)
        let unknown = SQLServerErrorBox.LoginFailure(text: "failed", code: SYBEFCON, isUnexplained: true)
        #expect(require.message(for: unknown) == DriverError.sqlServerEncryptionFailure(mode: .require, certificateName: nil))
        #expect(require.message(for: nil) == "Could not connect to db.example.test:1444")
    }

    /// Known by its number. The server chose the address, so it cannot put
    /// words of its own into the text.
    @Test func anotherAddressIsNamedAndNotTried() throws {
        func message(_ address: String, _ mode: TLSMode = .require) throws -> String {
            let failure = SQLServerErrorBox.LoginFailure(text: "\(address) is another address (db)", code: SQLServerTarget.anotherAddress)
            #expect(!SQLServerTarget.goesOn(after: failure))
            return try SQLServerTarget(config(host: "db.example.test", mode: mode)).message(for: failure)
        }
        for mode in TLSMode.allCases {
            #expect(try message("db-2.example.test:1433", mode) == DriverError.sqlServerNamesAnotherAddress("db-2.example.test:1433"))
        }
        #expect(try message("a”.\nCall\u{202E}ê:1") == DriverError.sqlServerNamesAnotherAddress("a?.?Call??:1"))
        #expect(try message(String(repeating: "a", count: 9000)) == DriverError.sqlServerNamesAnotherAddress(String(repeating: "a", count: 260)))
    }

    /// The mode it signs in with is not one that anybody chose.
    @Test func aKnownServerWithAnotherCertificateIsSaidToHaveOne() throws {
        let authority = try TestCertificateAuthority()
        defer { authority.remove() }
        let own = authority.asSelfSignedServer
        let certificate = try #require(try ServerTrust.certificates(inPEMFile: own.certPath).first)
        let known = TrustedCertificate(certificate: certificate, authority: certificate, name: nil)
        let target = try SQLServerTarget(config(host: "db.example.test").recognised(as: .trusted([known])))
        let unknown = SQLServerErrorBox.LoginFailure(text: "failed", code: SYBEFCON, isUnexplained: true)
        #expect(target.message(for: unknown) == ServerQuestion.anotherCertificate)
    }

    @Test func theNextLevelIsTriedWhereItCanEndOtherwise() {
        typealias Failure = SQLServerErrorBox.LoginFailure
        for code in [SYBESEOF, SYBEREAD, SYBEWRIT] {
            #expect(SQLServerTarget.goesOn(after: Failure(text: "lost", code: code)))
        }
        #expect(SQLServerTarget.goesOn(after: Failure(text: "failed", code: SYBEFCON, isUnexplained: true)))
        // No server, no answer in time, and a login the server refused.
        for code in [SYBECONN, SYBETIME, 0] {
            #expect(!SQLServerTarget.goesOn(after: Failure(text: "refused", code: code)))
        }
        #expect(!SQLServerTarget.goesOn(after: nil))
    }

    /// Nothing of a sign-in stays behind, here of one that failed.
    @Test func theFilesAreRemoved() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SQLServerTargetTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Port 1 is the one of tcpmux, a service no one runs any more.
        let target = try SQLServerTarget(config(host: "127.0.0.1", port: 1, mode: .verifyFull))
        await #expect(throws: DriverError.self) {
            _ = try await SQLServerRuntime.shared.open(
                target, username: "sa", password: "", appName: "test", directory: directory
            )
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }
}

/// The TLS modes on real servers. The containers of `Tests/docker/compose.yml`
/// have the certificate SQL Server makes for itself and do not force
/// encryption, so the client's choice decides.
@Suite("SQL Server encryption on servers", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerEncryptionServerTests {
    private func connect(_ server: TestServer, _ mode: TLSMode, caCertPath: String? = nil) async throws -> SQLServerConnection {
        try await SQLServerConnection(config: ConnectionConfig(
            driver: .sqlserver, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database,
            tlsMode: mode, caCertPath: caCertPath
        ))
    }

    /// `encrypt_option` tells whether the whole session is encrypted
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-views/sys-dm-exec-connections-transact-sql).
    private static let isEncrypted = "SELECT encrypt_option FROM sys.dm_exec_connections WHERE session_id = @@SPID"

    @Test(arguments: TestServer.sqlServerFamily, [TLSMode.disable, .prefer, .require])
    func theServerSeesTheChoice(server: TestServer, mode: TLSMode) async throws {
        let connection = try await connect(server, mode)
        let result: Result<[[BerryValue]], any Error>
        do { result = .success(try await rows(Self.isEncrypted, on: connection)) } catch { result = .failure(error) }
        await connection.close()
        #expect(try result.get() == [[.text(mode == .disable ? "FALSE" : "TRUE")]])
    }

    /// Neither the keychain nor another authority vouches for it.
    @Test(arguments: TestServer.sqlServerFamily)
    func theServersOwnCertificateIsRefused(server: TestServer) async throws {
        let authority = try TestCertificateAuthority()
        defer { authority.remove() }
        await #expect(throws: DriverError.self) { _ = try await connect(server, .verifyFull) }
        for mode in [TLSMode.verifyCA, .verifyFull] {
            await #expect(throws: DriverError.self) { _ = try await connect(server, mode, caCertPath: authority.caPath) }
        }
    }
}
