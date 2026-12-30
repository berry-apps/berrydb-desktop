import BerryCredentials
import BerryDriverKit
import BerryDriverTestKit
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryStore
@testable import BerryUI

/// The "Automatic" TLS setting in the connection sheet and in a window.
@MainActor
@Suite("Question about a database server", .serialized)
struct ServerQuestionTests {
    /// Leads to this Mac and is not taken for it, as the address of a server
    /// on the network is.
    nonisolated static let network = "127.1"

    private static let trusted = KnownServer.trusted([
        TrustedCertificate(certificate: Data([1]), authority: Data([1]), name: nil),
    ])

    private func sheet(_ profile: ConnectionProfile?) -> ConnectionSheet {
        ServerQuestionPictures.sheet(profile, tab: .general)
    }

    private func profile(_ server: KnownServer? = nil, driverID: String = "postgres") -> ConnectionProfile {
        var profile = ConnectionProfile(driverID: driverID, name: "Shop", host: "db.example", port: 5432, username: "app")
        profile.remember(server)
        return profile
    }

    // MARK: - The connection sheet

    @Test func aNewConnectionIsAutomatic() {
        #expect(sheet(nil).builtProfile().recognition == .new)
    }

    @Test func theSheetKeepsWhatIsRemembered() {
        #expect(sheet(profile(Self.trusted)).builtProfile().recognition == .known(Self.trusted))
        var earlier = profile()
        (earlier.tlsMode, earlier.tlsIsChosen) = (TLSMode.prefer.rawValue, nil)
        #expect(sheet(earlier).builtProfile().recognition == .earlier)
        earlier.driverID = "sqlserver"
        earlier.tlsMode = TLSMode.disable.rawValue
        #expect(sheet(earlier).builtProfile().recognition == .earlier)
    }

    @Test func theSheetKeepsWhetherTextsAreStored() {
        #expect(sheet(nil).builtProfile().keepsRoutineTexts)
        var without = profile()
        without.keepsRoutineTexts = false
        #expect(!sheet(without).builtProfile().keepsRoutineTexts)
    }

    /// Saving an older connection for another reason changes no sealed field.
    @Test func aModeByHandStaysAsItIsStored() {
        var chosen = profile()
        (chosen.tlsMode, chosen.tlsIsChosen) = (TLSMode.require.rawValue, nil)
        #expect(sheet(chosen).builtProfile().tlsIsChosen == nil)
        chosen.choose(.prefer)
        let built = sheet(chosen).builtProfile()
        #expect(built.recognition == nil && built.tlsMode == TLSMode.prefer.rawValue)
    }

    @Test func theSheetKeepsWhatTheAddressAsksFor() {
        var asking = profile(.verified)
        asking.tlsIsAskedFor = true
        let built = sheet(asking).builtProfile()
        #expect(built.tlsIsAskedFor == true && built.recognition == .known(.verified))
        asking.choose(.require)
        #expect(sheet(asking).builtProfile().tlsIsAskedFor == nil)
    }

    /// The first words say what was asked for, the rest where others can read.
    @Test func theQuestionSaysWhatTheAddressAsksFor() throws {
        let words = "The address you entered for this connection asks for encryption, but the server does not offer it."
        let network = try ServerQuestionPictures.asking(), tunnel = try ServerQuestionPictures.asking(throughSSHTunnel: true)
        let here = try ServerQuestionPictures.asking(host: "localhost"), gone = try ServerQuestionPictures.asking(before: .verified)
        let all = [network, tunnel, here, gone]
        #expect(all.allSatisfy { $0.explanation.hasPrefix(words) && $0.refusal.hasPrefix(words) })
        #expect(Set(all.map(\.explanation)).count == all.count)
        #expect(try !ServerQuestionPictures.question().explanation.contains(words))
    }

    @Test func anotherServerIsNotTheOneRemembered() {
        let known = profile(Self.trusted)
        let changes: [(inout ConnectionProfile) -> Void] = [
            { $0.host = "other.example" }, { $0.port = 5433 }, { $0.driverID = "mysql" },
            { $0.sshEnabled = true }, { $0.mongoAdditionalHosts = "b:1" }, { $0.tlsIsAskedFor = true },
        ]
        for change in changes {
            var changed = known
            change(&changed)
            #expect(!changed.hasServer(of: known))
        }
        var renamed = known
        (renamed.name, renamed.username, renamed.database) = ("Other", "admin", "x")
        #expect(renamed.hasServer(of: known))
    }

    /// Quiet where no network lies before the server.
    @Test func theHeaderSaysWhatAnOpenConnectionLacks() {
        func notice(_ server: KnownServer?, host: String = "db.example", mode: TLSMode? = nil) -> String? {
            var saved = profile(server)
            saved.host = host
            if let mode { saved.choose(mode) }
            return ConnectionTLSText.openNotice(for: saved.makeConfig(password: nil))?.title
        }
        #expect(notice(.withoutTLS) == L("Not encrypted"))
        #expect(notice(.withoutTLS, host: "localhost") == nil)
        #expect(notice(.verified) == nil)
        #expect(notice(Self.trusted) == nil)
        #expect(notice(.encryptedOnly(subject: nil)) == L("Not verified"))
        #expect(notice(.encryptedOnly(subject: nil), host: "localhost") == nil)
        var redis = profile(.encryptedOnly(subject: nil), driverID: "redis")
        #expect(ConnectionTLSText.openNotice(for: redis.makeConfig(password: nil))?.title == L("Not verified"))
        redis.remember(.verified)
        #expect(ConnectionTLSText.openNotice(for: redis.makeConfig(password: nil)) == nil)
        #expect(notice(nil, mode: .disable) == L("Not encrypted"))
        #expect(notice(nil, mode: .require) == L("Not verified"))
        #expect(notice(nil, mode: .verifyFull) == nil)
        #expect(ConnectionTLSText.openNotice(for: .sqlite(path: "/x")) == nil)
    }

    // MARK: - A saved SQL Server connection

    /// The server answers the pre-login with ENCRYPT_NOT_SUP, so nothing about
    /// it can be verified.
    @Test(arguments: [TLSMode.verifyCA, .verifyFull, .require], [true, false])
    func aSavedCheckOfTheCertificateAsksBeforeTheSignIn(mode: TLSMode, isAttended: Bool) async throws {
        let server = try await PlainStubServer(greeting: "") { _ in
            [4, 1, 0, 15, 0, 0, 1, 0, 1, 0, 6, 0, 1, 0xFF, 2]
        }
        defer { server.stop() }
        var saved = profile(driverID: "sqlserver")
        (saved.host, saved.port, saved.tlsMode) = (Self.network, server.port, mode.rawValue)
        let config = saved.makeConfig(password: "secret")

        func signIn() async throws -> ServerRecognition? {
            try await config.meetingServer(isAttended: isAttended) { try $0.checkTLSChoice() }.1.recognition
        }
        if mode == .require {
            #expect(try await signIn() == (isAttended ? .known(.withoutTLS) : .earlier))
        } else {
            let question = await #expect(throws: ServerQuestion.self) { try await signIn() }
            #expect(question?.finding == .withoutTLS)
        }
    }

    // MARK: - A window

    /// Saves and connects in a window that seals its connections, as the app
    /// does.
    private func connected(
        to port: Int, host: String = network, asksForTLS: Bool? = nil,
        _ body: (WorkspaceViewModel, ConnectionProfile) async throws -> Void
    ) async throws {
        let path = NSTemporaryDirectory() + "berry-server-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let server = StubDatabaseServer()
        var profile = server.profile
        (profile.host, profile.port, profile.tlsIsAskedFor) = (host, port, asksForTLS)
        profile.remember(nil)
        let window = try server.window(on: path, sealKeys: ConnectionSealFlowTests.KeyBox().store)
        window.save(profile: profile, secrets: ConnectionSecrets())
        await window.connect(profile: profile)
        try await body(window, profile)
        window.disconnect()
    }

    private func wait(until isDone: () -> Bool) async throws {
        for _ in 0..<500 where !isDone() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(isDone())
    }

    @Test func theAnswerIsRememberedAndConnects() async throws {
        let server = try await PlainStubServer(answer: "N")
        defer { server.stop() }
        try await connected(to: server.port) { window, profile in
            let question = try #require(window.serverQuestion)
            #expect(question.finding == .withoutTLS)
            #expect(window.session == nil)
            #expect(window.errorMessage == question.refusal)

            window.answer(question, with: .trust(.withoutTLS))
            #expect(window.serverQuestion == nil)
            try await wait { window.session != nil }

            #expect(window.savedProfile(id: profile.id)?.recognition == .known(.withoutTLS))
            #expect(window.serverNotice?.title == L("Not encrypted"))
            // Never again for the same server.
            await window.connect(profile: try #require(window.savedProfile(id: profile.id)))
            #expect(window.serverQuestion == nil && window.session != nil)
            #expect(window.connectionQuestion == nil)
        }
    }

    /// What the app itself writes about a server on the default setting is no
    /// change of the connection.
    @Test func theSecondConnectAsksNothing() async throws {
        let server = try await PlainStubServer(answer: "N")
        defer { server.stop() }
        try await connected(to: server.port, host: "localhost") { window, profile in
            for _ in 0..<2 {
                #expect(window.session != nil)
                #expect(window.connectionQuestion == nil && window.serverQuestion == nil)
                #expect(window.unconfirmedConnections() == nil)
                #expect(window.savedProfile(id: profile.id)?.recognition == .known(.withoutTLS))
                await window.connect(profile: try #require(window.savedProfile(id: profile.id)))
            }
        }
    }

    /// Something else wrote that the server needs no TLS.
    @Test func aServerTheAppDidNotRememberIsNotTrusted() async throws {
        let server = try await PlainStubServer(answer: "N")
        defer { server.stop() }
        try await connected(to: server.port) { window, profile in
            window.dismissServerQuestion()
            let store = try #require(window.store)
            try #require(try store.remember(.withoutTLS, for: profile, sealKey: nil, key: { nil }))

            await window.connect(profile: profile)
            #expect(window.connectionQuestion?.reason == .changed)
            #expect(window.session == nil && window.serverQuestion == nil)
            #expect(window.review(of: profile).profile?.recognition == .new)

            let shown = try store.sealedConnections(key: try window.seals.key(for: store))
            _ = try store.confirm(shown, key: try #require(try window.seals.key(for: store)))
            await window.connect(profile: profile)
            #expect(window.serverQuestion?.finding == .withoutTLS)
            #expect(window.session == nil)
        }
    }

    /// Whether the remembered server is the one the app stored cannot be told
    /// then. The answer counts as long as the window is open.
    @Test func withALockedKeychainTheServerIsAskedAboutOnce() async throws {
        let server = try await PlainStubServer(answer: "N")
        defer { server.stop() }
        let path = NSTemporaryDirectory() + "berry-server-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let stub = StubDatabaseServer(), box = ConnectionSealFlowTests.KeyBox()
        var profile = stub.profile
        (profile.host, profile.port) = (Self.network, server.port)
        profile.remember(.withoutTLS)
        let first = try stub.window(on: path, sealKeys: box.store)
        first.save(profile: profile, secrets: ConnectionSecrets())
        try #require(first.savedProfile(id: profile.id)?.recognition == .known(.withoutTLS))
        box.isLocked = true
        let window = try stub.window(on: path, sealKeys: box.store)
        await window.connect(profile: profile)
        let locked = try #require(window.connectionQuestion)
        try #require(locked.reason == .locked)

        window.connect(after: locked, withoutSecrets: true)
        try await wait { window.serverQuestion != nil && !window.isConnecting }
        #expect(window.session == nil)
        window.answer(try #require(window.serverQuestion), with: .trust(.withoutTLS))
        try await wait { window.session != nil && !window.isConnecting }
        #expect(window.storeError == nil)

        await window.connect(profile: profile)
        #expect(window.serverQuestion == nil && window.connectionQuestion == nil && window.session != nil)
        window.disconnect()
    }

    /// The Keychain is unlocked while the question is open.
    @Test func aQuestionFromALockedKeychainIsAskedAgainForThePasswords() async throws {
        let server = try await PlainStubServer(answer: "N")
        defer { server.stop() }
        let path = NSTemporaryDirectory() + "berry-server-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let stub = StubDatabaseServer(), box = ConnectionSealFlowTests.KeyBox()
        var profile = stub.profile
        (profile.host, profile.port) = (Self.network, server.port)
        profile.remember(nil)
        let first = try stub.window(on: path, sealKeys: box.store)
        first.save(profile: profile, secrets: ConnectionSecrets())
        try #require(first.savedProfile(id: profile.id)?.recognition == .new)
        box.isLocked = true
        let window = try stub.window(on: path, sealKeys: box.store)
        await window.connect(profile: profile)
        window.connect(after: try #require(window.connectionQuestion), withoutSecrets: true)
        try await wait { window.serverQuestion != nil && !window.isConnecting }

        box.isLocked = false
        window.answer(try #require(window.serverQuestion), with: .trust(.withoutTLS))
        try await wait { window.serverQuestion != nil && !window.isConnecting }
        #expect(window.session == nil)
        #expect(window.savedProfile(id: profile.id)?.recognition == .new)

        window.answer(try #require(window.serverQuestion), with: .trust(.withoutTLS))
        try await wait { window.session != nil && !window.isConnecting }
        #expect(window.savedProfile(id: profile.id)?.recognition == .known(.withoutTLS))
        window.disconnect()
    }

    @Test func anAnswerThatCannotBeStoredCountsInTheWindow() async throws {
        let server = try await PlainStubServer(answer: "N")
        defer { server.stop() }
        try await connected(to: server.port) { window, profile in
            try #require(window.store).executeForTesting("""
                CREATE TRIGGER keeps_server BEFORE UPDATE OF tlsKnownServer ON connection_profile
                BEGIN SELECT RAISE(ABORT, 'not now'); END
                """)
            window.answer(try #require(window.serverQuestion), with: .trust(.withoutTLS))
            try await wait { window.session != nil && !window.isConnecting }
            #expect(window.storeError != nil)
            let saved = try #require(window.savedProfile(id: profile.id))
            #expect(saved.recognition == .new)
            await window.connect(profile: saved)
            #expect(window.serverQuestion == nil && window.session != nil)
        }
    }

    /// On this Mac nothing is asked otherwise.
    @Test func anAddressThatAsksForEncryptionIsAskedAboutOnce() async throws {
        let server = try await PlainStubServer(answer: "N")
        defer { server.stop() }
        try await connected(to: server.port, host: "localhost") { window, _ in
            #expect(window.serverQuestion == nil && window.session != nil)
        }
        try await connected(to: server.port, host: "localhost", asksForTLS: true) { window, profile in
            let question = try #require(window.serverQuestion)
            #expect(question.addressAsksForTLS && window.session == nil)

            window.answer(question, with: .trust(.withoutTLS))
            try await wait { window.session != nil }

            let saved = try #require(window.savedProfile(id: profile.id))
            #expect(saved.recognition == .known(.withoutTLS) && saved.tlsIsAskedFor == true)
            await window.connect(profile: saved)
            #expect(window.serverQuestion == nil && window.session != nil)
        }
    }

    /// A URL that asks for encryption was pasted over a connection that goes
    /// on without. What another window found out before does not count.
    @Test func anAddressPastedLaterIsAskedAbout() async throws {
        let server = try await PlainStubServer(answer: "N")
        defer { server.stop() }
        try await connected(to: server.port, host: "localhost") { window, profile in
            var pasted = try #require(window.savedProfile(id: profile.id))
            try #require(pasted.recognition == .known(.withoutTLS))
            pasted.tlsIsAskedFor = true
            pasted.remember(nil)
            window.save(profile: pasted, secrets: ConnectionSecrets())
            #expect(window.savedProfile(id: profile.id)?.recognition == .new)
            await window.connect(profile: try #require(window.savedProfile(id: profile.id)))
            #expect(window.serverQuestion?.addressAsksForTLS == true)
        }
    }

    @Test func aTunnelInsteadOpensTheEditor() async throws {
        let server = try await PlainStubServer(answer: "N")
        defer { server.stop() }
        try await connected(to: server.port) { window, profile in
            window.answer(try #require(window.serverQuestion), with: .useTunnel)
            let edited = try #require(window.takeTunnelToEdit())
            #expect(edited.id == profile.id && edited.sshEnabled && edited.recognition == .new)
            #expect(window.takeTunnelToEdit() == nil)
            #expect(window.savedProfile(id: profile.id)?.recognition == .new)
        }
    }

    /// The window kept the connection as it was before it was opened elsewhere.
    @Test func savingAnOlderCopyKeepsTheServer() async throws {
        let server = try await PlainStubServer(answer: "N")
        defer { server.stop() }
        try await connected(to: server.port) { window, profile in
            window.answer(try #require(window.serverQuestion), with: .trust(.withoutTLS))
            try await wait { window.session != nil }
            var edited = profile
            edited.name = profile.name + " 2"
            window.save(profile: edited, secrets: ConnectionSecrets())
            #expect(window.savedProfile(id: profile.id)?.recognition == .known(.withoutTLS))
        }
    }

    /// A server found by a test in the editor is saved with the connection.
    @Test func theServerOfATestIsSaved() async throws {
        let server = try await PlainStubServer(answer: "N")
        defer { server.stop() }
        try await connected(to: server.port) { window, profile in
            var tested = profile
            tested.name = profile.name + " 2"
            tested.remember(.withoutTLS)
            #expect(await window.saveEdited(profile: tested, secrets: ConnectionSecrets()))
            let saved = try #require(window.savedProfile(id: profile.id))
            #expect(saved.recognition == .known(.withoutTLS) && saved.name == tested.name)
        }
    }

    /// Another window met the server while the editor was open.
    @Test func anEditorWithoutATestKeepsTheNewerServer() async throws {
        let server = try await PlainStubServer(answer: "N")
        defer { server.stop() }
        try await connected(to: server.port) { window, profile in
            let store = try #require(window.store)
            let key = try window.seals.key(for: store)
            try #require(try store.remember(.verified, for: profile, sealKey: key, key: { nil }))
            var opened = profile
            opened.remember(.withoutTLS)
            var edited = opened
            edited.name = profile.name + " 2"
            #expect(await window.saveEdited(profile: edited, secrets: ConnectionSecrets(), opened: opened))
            let saved = try #require(window.savedProfile(id: profile.id))
            #expect(saved.recognition == .known(.verified) && saved.name == edited.name)
        }
    }

    // MARK: - The file of an authority

    @Test func aFileHasToVouchForTheServer() throws {
        let ca = try TestCertificateAuthority(), other = try TestCertificateAuthority()
        defer {
            ca.remove()
            other.remove()
        }
        let leaf = try ca.issue("server", subjectAltName: "DNS:db.example")
        func outcome(_ path: String, host: String, driver: DriverID = .postgres) throws -> ServerQuestionSheet.FileOutcome {
            let question = try ServerQuestionPictures.question(certificate: leaf.certPath, host: host, driver: driver)
            return ServerQuestionSheet.outcome(of: URL(fileURLWithPath: path), for: question)
        }
        func isRefused(_ path: String) throws -> Bool {
            if case .problem = try outcome(path, host: "db.example") { return true }
            return false
        }
        let file = URL(fileURLWithPath: ca.caPath)
        #expect(try outcome(ca.caPath, host: "db.example") == .answer(.caFile(file, .verifyFull)))
        #expect(try outcome(ca.caPath, host: "other.example") == .answer(.caFile(file, .verifyCA)))
        // Redis checks the name in every mode, and goes by the one there is.
        guard case .answer(.trust(let server)) = try outcome(ca.caPath, host: "other.example", driver: .redis) else {
            Issue.record("no way on for Redis")
            return
        }
        #expect(server.certificates.first?.name == "db.example")
        #expect(try isRefused(other.caPath))
        #expect(try isRefused(leaf.keyPath))
    }
}

/// For a person to look at.
@MainActor
@Suite("Pictures of the question about a server", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct ServerQuestionPictures {
    static func sheet(_ profile: ConnectionProfile?, tab: ConnectionSheet.ConfigTab) -> ConnectionSheet {
        ConnectionSheet(
            profile: profile, availableDrivers: [.postgres, .mysql, .sqlserver, .mongodb],
            onTest: { _, _ in ConnectionTestReport(steps: [], errorMessage: nil) }, onSave: { _, _ in true }, tab: tab)
    }

    static func question(
        certificate path: String? = nil, host: String = "db.example", driver: DriverID = .postgres, before: KnownServer? = nil
    ) throws -> ServerQuestion {
        let config = ConnectionConfig(driver: driver, name: "Shop", host: host, port: driver.defaultPort)
        let check = try #require(ServerProbe.all(for: config).first)
        var finding = ServerQuestion.Finding.withoutTLS
        if let path {
            let chain = try TestCertificateAuthority.chain(path)
            finding = .certificate(try #require(ServerCertificate(chain: chain, host: host)))
        }
        return ServerQuestion(config, at: check, finding: finding, before: before)
    }

    /// About a server without TLS, for an address that asks for it.
    static func asking(host: String = "db.example", throughSSHTunnel: Bool = false, before: KnownServer? = nil) throws -> ServerQuestion {
        var config = ConnectionConfig(
            driver: .postgres, name: "Shop", host: throughSSHTunnel ? "127.0.0.1" : host, port: 5432,
            throughSSHTunnel: throughSSHTunnel, tlsServerName: throughSSHTunnel ? host : nil)
        config.asksForTLS = true
        return ServerQuestion(config, at: try #require(ServerProbe(config)), finding: .withoutTLS, before: before)
    }

    @Test func theQuestions() async throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let leaf = try ca.issue("server", subjectAltName: "DNS:db.example")
        let second = try TestCertificateAuthority()
        defer { second.remove() }
        let old = TrustedCertificate(certificate: Data([1, 2, 3]), authority: nil, name: "db.example")
        let start = try #require(try TestCertificateAuthority.chain(second.caPath).first)
        let earlierStart = TrustedCertificate(certificate: start, authority: start, name: nil)
        let nameless = try ca.issue("nameless", subjectAltName: "IP:10.0.0.9")
        let questions: [(String, ServerQuestion)] = [
            ("self-signed", try Self.question(certificate: ca.caPath)),
            ("own-authority", try Self.question(certificate: leaf.certPath)),
            ("other-name", try Self.question(certificate: leaf.certPath, host: "db2.example")),
            ("sqlserver", try Self.question(certificate: ca.caPath, driver: .sqlserver)),
            ("another", try Self.question(certificate: ca.caPath, before: .trusted([old]))),
            ("new-at-each-start", try Self.question(certificate: ca.caPath, before: .trusted([earlierStart]))),
            ("without-a-check", try Self.question(certificate: nameless.certPath, driver: .redis)),
            ("no-longer-verified", try Self.question(certificate: ca.caPath, before: .verified)),
            ("without-tls", try Self.question()),
            ("tls-gone", try Self.question(before: .trusted([old]))),
            ("asked-for", try Self.asking()),
            ("asked-for-tunnel", try Self.asking(throughSSHTunnel: true)),
            ("asked-for-this-mac", try Self.asking(host: "localhost")),
            ("asked-for-gone", try Self.asking(before: .verified)),
        ]
        for (name, question) in questions {
            try await ViewSnapshot.write(
                "server-\(name)", size: CGSize(width: 500, height: 560),
                ServerQuestionSheet(question: question, connection: "Shop") { _ in })
        }
    }

    @Test func theSettings() async throws {
        let trusted = TrustedCertificate(certificate: Data([1, 2, 3]), authority: nil, name: "db.example")
        let states: [(String, KnownServer?)] = [
            ("new", nil), ("verified", .verified), ("trusted", .trusted([trusted])), ("without-tls", .withoutTLS),
            ("without-a-check", .encryptedOnly(subject: nil)),
        ]
        for (name, server) in states {
            var profile = ConnectionProfile(driverID: "postgres", name: "Shop", host: "db.example", port: 5432)
            profile.remember(server)
            try await ViewSnapshot.write("tls-automatic-\(name)", size: CGSize(width: 540, height: 660), Self.sheet(profile, tab: .tls))
        }
        var profile = ConnectionProfile(driverID: "postgres", name: "Shop", host: "db.example", port: 5432)
        profile.choose(.require)
        try await ViewSnapshot.write("tls-advanced", size: CGSize(width: 540, height: 660), Self.sheet(profile, tab: .tls))
    }

    @Test func theMark() async throws {
        let marks = HStack(spacing: 24) {
            ForEach([TLSMode.disable, .require], id: \.self) { mode in
                let config = ConnectionConfig(driver: .postgres, name: "Shop", host: "db.example", tlsMode: mode)
                if let notice = ConnectionTLSText.openNotice(for: config) { ServerMark(notice: notice) {} }
            }
        }
        try await ViewSnapshot.write("server-mark", size: CGSize(width: 320, height: 60), marks)
    }
}
