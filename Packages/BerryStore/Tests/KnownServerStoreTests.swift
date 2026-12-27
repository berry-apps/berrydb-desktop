import BerryDriverKit
import Foundation
import GRDB
import Testing

@testable import BerryStore

/// What a stored connection says about its TLS mode and its server.
@Suite("Known servers in the store")
struct KnownServerStoreTests {
    private let trusted = KnownServer.trusted([TrustedCertificate(certificate: Data([1, 2]), authority: Data([3]), name: "db.example")])

    private func saved(_ profile: ConnectionProfile) throws -> (BerryStore, ConnectionProfile) {
        let store = try BerryStore(path: ":memory:")
        try store.save(profile)
        return (store, profile)
    }

    /// The columns are empty after the update. "Prefer" was the default then,
    /// and the driver for SQL Server used no mode at all. One that names a
    /// check of the certificate has that server met before a sign-in.
    @Test(arguments: [
        ("postgres", "prefer", ServerRecognition.earlier), ("mongodb", "prefer", .earlier), ("postgres", "require", nil),
        ("postgres", "disable", nil), ("sqlserver", "disable", .earlier), ("sqlserver", "prefer", .earlier),
        ("sqlserver", "require", .earlier), ("sqlserver", "verifyCA", .new), ("sqlserver", "verifyFull", .new),
        ("postgres", "verifyFull", nil),
        ("sqlserver", "no-such-mode", nil), ("sqlite", "prefer", nil), ("libsql", "prefer", nil),
    ] as [(String, String, ServerRecognition?)])
    func aRowFromBefore(driver: String, mode: String, expected: ServerRecognition?) throws {
        var configuration = Configuration()
        configuration.prepareDatabase { db in try SQLiteVecExtension.install(into: db) }
        let queue = try DatabaseQueue(path: ":memory:", configuration: configuration)
        try BerryStore.migrator.migrate(queue, upTo: "v242-schema-baseline")
        let id = UUID()
        try queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO connection_profile
                        (id, driverID, name, sortOrder, createdAt, tlsMode, sshEnabled, historyEnabled, elasticsearchAPIKeyEnabled)
                    VALUES (?, ?, 'old', 0, ?, ?, 0, 1, 0)
                    """,
                arguments: [id, driver, Date(), mode])
        }
        try BerryStore.migrator.migrate(queue)

        let loaded = try #require(try queue.read { try ConnectionProfile.fetchOne($0, key: id) })

        #expect(loaded.recognition == expected)
        let config = loaded.makeConfig(password: nil)
        #expect(config.recognition == expected)
        if expected == .earlier { #expect(config.tlsMode == .prefer) }
    }

    /// The file goes along until the server is known in another way.
    @Test(arguments: [TLSMode.verifyCA, .verifyFull])
    func aCAFileFromBeforeIsTriedAtTheMeeting(mode: TLSMode) {
        var profile = ConnectionProfile(driverID: "sqlserver", name: "s", host: "db.example", tlsMode: mode.rawValue)
        profile.tlsCACertPath = "/ca.pem"
        let config = profile.makeConfig(password: nil)
        #expect(config.recognition == .new && config.tlsMode == mode && config.caCertPath == "/ca.pem")
        #expect(config.recognised(as: .verified).caCertPath == nil)
        profile.remember(nil)
        #expect(profile.makeConfig(password: nil).caCertPath == nil)
    }

    @Test func aModePickedAfterTheUpdateIsAChoice() {
        var profile = ConnectionProfile(driverID: "sqlserver", name: "s", host: "db.example")
        profile.choose(.disable)
        #expect(profile.recognition == nil)
        #expect(profile.makeConfig(password: nil).tlsMode == .disable)
        profile.choose(.prefer)
        #expect(profile.recognition == nil)
    }

    @Test func theServerIsRememberedAndUsed() throws {
        let (store, opened) = try saved(ConnectionProfile(driverID: "postgres", name: "p", host: "db.example", port: 5432))
        #expect(try store.remember(trusted, for: opened, sealKey: nil, key: { nil }))

        let loaded = try #require(try store.connectionProfile(id: opened.id))

        #expect(loaded.recognition == .known(trusted))
        #expect(loaded.makeConfig(password: nil).tlsMode == .verifyFull)
        #expect(loaded.makeConfig(password: nil).trustedCertificates.count == 1)
    }

    @Test func aValueThatCannotBeReadAsksAgain() throws {
        let (store, opened) = try saved(ConnectionProfile(driverID: "postgres", name: "p", host: "db.example"))
        try store.remember(.withoutTLS, for: opened, sealKey: nil, key: { nil })
        for value in ["NULL", "''", "'{}'"] {
            try store.executeForTesting("UPDATE connection_profile SET tlsKnownServer = \(value)")
            let recognition = try store.connectionProfile(id: opened.id)?.recognition
            #expect(recognition == .new, "\(value)")
        }
    }

    @Test func whatTheAddressAsksForIsKept() throws {
        var pasted = ConnectionProfile(driverID: "postgres", name: "p", host: "db.example")
        pasted.remember(nil)
        pasted.tlsIsAskedFor = true
        let (store, opened) = try saved(pasted)
        #expect(opened.makeConfig(password: nil).asksForTLS)

        // Found by a connection that did not ask, so nobody agreed to it.
        var before = opened
        before.tlsIsAskedFor = nil
        #expect(try !store.remember(.withoutTLS, for: before, sealKey: nil, key: { nil }))
        #expect(try store.remember(.withoutTLS, for: opened, sealKey: nil, key: { nil }))

        var loaded = try #require(try store.connectionProfile(id: opened.id))
        #expect(loaded.recognition == .known(.withoutTLS) && loaded.tlsIsAskedFor == true)
        loaded.choose(.require)
        #expect(loaded.tlsIsAskedFor == nil)
        #expect(!loaded.makeConfig(password: nil).asksForTLS)
    }

    /// The connection was edited while it was being opened.
    @Test func anEditedConnectionIsLeftAlone() throws {
        let (store, opened) = try saved(ConnectionProfile(driverID: "postgres", name: "p", host: "db.example"))
        var edited = opened
        edited.host = "other.example"
        try store.save(edited)
        #expect(try !store.remember(.verified, for: opened, sealKey: nil, key: { nil }))
        edited = opened
        edited.choose(.require)
        try store.save(edited)
        #expect(try !store.remember(.verified, for: opened, sealKey: nil, key: { nil }))
        edited = opened
        edited.name = "renamed"
        try store.save(edited)
        #expect(try store.remember(.verified, for: opened, sealKey: nil, key: { nil }))
        #expect(try store.connectionProfile(id: opened.id)?.name == "renamed")
    }
}
