import BerryDriverKit
import CryptoKit
import Foundation
import GRDB
import Testing

@testable import BerryStore

/// Names that were made from a host which held a whole URL.
@Suite("Connection names made from a URL")
struct ConnectionNameMigrationTests {
    private static let before = "v244-known-server"
    private static let url = "postgres://ann:s3cret@db.example:5432/shop"

    private func queueBeforeMigration(path: String = ":memory:") throws -> DatabaseQueue {
        var configuration = Configuration()
        configuration.prepareDatabase { db in try SQLiteVecExtension.install(into: db) }
        let queue = try DatabaseQueue(path: path, configuration: configuration)
        try BerryStore.migrator.migrate(queue, upTo: Self.before)
        return queue
    }

    /// Written as SQL: the record of today can name columns that later
    /// migrations add.
    private func insert(_ name: String, driverID: String = "postgres", host: String? = nil, username: String? = nil, into queue: DatabaseQueue)
        throws -> UUID
    {
        let id = UUID()
        try queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO connection_profile
                        (id, driverID, name, host, username, sortOrder, createdAt, tlsMode, sshEnabled, historyEnabled,
                         elasticsearchAPIKeyEnabled)
                    VALUES (?, ?, ?, ?, ?, 0, ?, 'prefer', 0, 1, 0)
                    """,
                arguments: [id, driverID, name, host, username, Date()])
        }
        return id
    }

    private func name(of id: UUID, in queue: DatabaseQueue) throws -> String? {
        try queue.read { try String.fetchOne($0, sql: "SELECT name FROM connection_profile WHERE id = ?", arguments: [id]) }
    }

    @Test(arguments: [
        ("postgres", url, "ann@db.example"), ("postgres", "app@\(url)", "ann@db.example"),
        ("postgres", "\(url) copy", "ann@db.example copy"), ("postgres", "\(url) bản sao copy", "ann@db.example bản sao copy"),
        ("postgres", " \(url)\n", "ann@db.example"), ("mysql", "mysql://a%40b:s3cret@10.0.0.7", "a@b@10.0.0.7"),
        ("redis", "redis://:s3cret@cache.example", "cache.example"), ("redis", "app@redis://:s3cret@cache.example", "app@cache.example"),
        ("postgres", "postgres://ann:s3 cret@[fe80::1%25en0]:5432", "ann@fe80::1%en0"),
        ("elasticsearch", "https://ann:s3cret@[::1]:9200", "ann@[::1]"),
        ("mongodb", "mongodb://ann:s3cret@a.example:27017,b.example:27017/shop?tls=true", "ann@a.example"),
        ("postgres", "jdbc:postgresql://db.example/shop?user=ann&password=s3cret", "ann@db.example"),
        ("sqlserver", "jdbc:sqlserver://db.example:1433;user=ann;password=s3cret", "ann@db.example"),
    ] as [(String, String, String)])
    func aURLBecomesItsUserAndHost(driverID: String, saved: String, expected: String) throws {
        let queue = try queueBeforeMigration()
        let id = try insert(saved, driverID: driverID, host: saved, into: queue)
        try BerryStore.migrator.migrate(queue)
        #expect(try name(of: id, in: queue) == expected)
    }

    /// The port was saved apart from the host.
    @Test(arguments: [
        ("ann:s3cret@db.example", "ann:s3cret@db.example", "ann@db.example"),
        ("app@ann:s3cret@db.example", "ann:s3cret@db.example", "ann@db.example"),
        ("ann:s3cret@db.example:5432", "ann:s3cret@db.example", "ann@db.example"),
        ("app@:s3cret@db.example:5432 copy", ":s3cret@db.example", "app@db.example copy"),
        ("ann:s3 c:r@et@[::1]", "ann:s3 c:r@et@[::1]", "ann@::1"), ("ann:12/cret@db.example", "ann:12/cret@db.example", "postgres"),
        ("ann:s3cret@db.example", "db.example", "ann:s3cret@db.example"), ("team:shop@berlin", "db.example", "team:shop@berlin"),
        ("ann@db.example:5432", "db.example", "ann@db.example:5432"),
        ("postgres://ann:12/cret@db.example", "postgres://ann:12/cret@db.example", "postgres"),
    ] as [(String, String, String)])
    func aNameThatIsTheHostWithAPasswordLosesIt(saved: String, host: String, expected: String) throws {
        let queue = try queueBeforeMigration()
        let id = try insert(saved, host: host, username: "app", into: queue)
        try BerryStore.migrator.migrate(queue)
        #expect(try name(of: id, in: queue) == expected)
    }

    /// A password that is not encoded can hold what ends a host.
    @Test func aURLThatReadsInTwoWaysGivesWayToTheSavedHost() throws {
        let queue = try queueBeforeMigration()
        let saved = "postgres://ann:s3/cret@db.example/shop"
        let corrected = try insert(saved, host: "db.example", username: "app", into: queue)
        let open = try insert(saved, host: saved, username: "app", into: queue)
        try BerryStore.migrator.migrate(queue)
        #expect(try name(of: corrected, in: queue) == "app@db.example")
        #expect(try name(of: open, in: queue) == "postgres")
    }

    @Test(arguments: [
        "Shop", "ann@db.example", "postgres://db.example:5432/shop", "postgres://ann@db.example/shop", "postgres://ann:@db.example",
        "Shop \(url)", "\(url) in Berlin", "Shop: \(url)", "wiki https://wiki.example/a:b",
        "http://localhost:9200 @home", "https://es.example:9200 ops@example.com", "https://es.example:9200/ @staging",
        "http://[::1]:9200 @home", "mongodb://a.example:27017,b.example:27017/ @home",
    ])
    func anyOtherNameStays(saved: String) throws {
        let queue = try queueBeforeMigration()
        let id = try insert(saved, host: "db.example", into: queue)
        try BerryStore.migrator.migrate(queue)
        #expect(try name(of: id, in: queue) == saved)
    }

    /// The host is left to the person, and so is all else of the connection.
    @Test func onlyTheNameChanges() throws {
        let queue = try queueBeforeMigration()
        let id = try insert(Self.url, host: Self.url, username: "app", into: queue)
        func row() throws -> Row? {
            try queue.read { try Row.fetchOne($0, sql: "SELECT host, username, tlsMode, addressSeal FROM connection_profile WHERE id = ?", arguments: [id]) }
        }
        let old = try row()
        try BerryStore.migrator.migrate(queue)
        #expect(try row() == old)
    }

    /// The key that seals is not at hand, so the connection is as strict as
    /// any whose name something else changed.
    @Test func aSealedNameThatChangesHasToBeConfirmed() throws {
        let queue = try queueBeforeMigration(), key = SymmetricKey(size: .bits256)
        let profiles = [Self.url, "Shop"].map { ConnectionProfile(driverID: "postgres", name: $0) }
        // The record names columns that the old store does not have, so the
        // seals are made in one of today. They cover the same there: an option
        // that came later is left out while it has its default.
        let today = try queueBeforeMigration()
        try BerryStore.migrator.migrate(today)
        try today.write { db in for profile in profiles { try profile.insertKnownColumns(db) } }
        try BerryStore(dbQueue: today).sealAllConnections(key: key) { _ in false }
        for profile in profiles {
            let row = try today.read { db in
                try Row.fetchOne(db, sql: "SELECT addressSeal, protectionSeal FROM connection_profile WHERE id = ?", arguments: [profile.id])
            }
            let seals = try #require(row)
            let (address, protection): (Data?, Data?) = (seals["addressSeal"], seals["protectionSeal"])
            #expect(address != nil && protection != nil)
            try queue.write { db in
                try profile.insertKnownColumns(db)
                try db.execute(
                    sql: "UPDATE connection_profile SET addressSeal = ?, protectionSeal = ? WHERE id = ?",
                    arguments: [address, protection, profile.id]
                )
            }
        }
        try BerryStore.migrator.migrate(queue)
        let store = BerryStore(dbQueue: queue)
        let saved = try profiles.map { profile in try #require(try store.sealedConnection(id: profile.id, key: key)) }
        #expect(saved.map(\.isAddressSealed) == [true, true])
        #expect(saved.map(\.isProtectionSealed) == [false, true])
    }

    @Test func theFileKeepsNoCopyOfTheName() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite").path
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        func holdsPassword() -> Bool {
            ["", "-wal"].contains { suffix in
                FileManager.default.contents(atPath: path + suffix)?.range(of: Data("s3cret".utf8)) != nil
            }
        }
        do {
            let queue = try queueBeforeMigration(path: path)
            // The task of the earlier migration is done in a store in use.
            try queue.write { db in
                try db.execute(sql: "DELETE FROM store_maintenance")
                try db.execute(sql: "PRAGMA secure_delete = OFF")
            }
            _ = try insert(Self.url, host: "db.example", into: queue)
            try queue.close()
        }
        #expect(holdsPassword())
        let store = try BerryStore(path: path)
        store.eraseDeletedContent()
        #expect(try store.allProfiles().map(\.name) == ["ann@db.example"])
        #expect(!holdsPassword())
        #expect(try store.read { try String.fetchAll($0, sql: "SELECT task FROM store_maintenance") } == [])
    }

    // MARK: A host that still holds a URL

    @Test func aConnectionDoesNotGetThePasswordInItsHost() {
        var profile = ConnectionProfile(
            driverID: "mongodb", name: "Shop", host: "mongodb://ann:s3cret@db.example", port: 27017,
            mongoAdditionalHosts: "b.example:27017, ann:s3cret@c.example:27017")
        let config = profile.makeConfig(password: nil)
        #expect(config.host == "mongodb://ann:••••••@db.example")
        #expect(config.additionalHosts == ["b.example:27017", "ann:••••••@c.example:27017"])
        // The token of libSQL is read from there.
        profile = ConnectionProfile(driverID: "libsql", name: "Edge", host: "libsql://db.example?authToken=abc")
        #expect(profile.makeConfig(password: nil).host == profile.host)
        #expect(profile.shownHost == "libsql://db.example")
    }
}
