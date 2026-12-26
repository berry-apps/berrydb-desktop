import BerryDriverKit
import Foundation
import GRDB
import Testing

@testable import BerryStore

@Suite("Protection of stored connections")
struct ConnectionProtectionStoreTests {
    @Test(arguments: [
        nil, .development, .staging, .production, .custom(name: "Khách hàng", color: .teal),
    ] as [EnvironmentLabel?])
    func aLabelIsReadBackAsItWasSaved(label: EnvironmentLabel?) throws {
        let store = try BerryStore(path: ":memory:")
        var profile = ConnectionProfile(driverID: "postgres", name: "Shop", envColor: "production")
        profile.environment = label
        try store.save(profile)
        let saved = try #require(try store.allProfiles().first)
        #expect(saved.environment == label)
        #expect(saved.isProduction == (label == .production))
    }

    @Test(arguments: ["blue", "Production", "red", ""])
    func aValueWithoutAMeaningIsNoLabel(stored: String) {
        #expect(ConnectionProfile(driverID: "postgres", name: "Shop", envColor: stored).environment == nil)
    }

    @Test(arguments: [("never", .never), ("destructive", .destructive), ("everyWrite", .everyWrite), ("someday", .everyWrite)] as [(String, WriteConfirmation)])
    func aLevelIsReadBackAndAnUnknownOneIsTheStrictest(stored: String, level: WriteConfirmation) throws {
        let store = try BerryStore(path: ":memory:")
        var chosen = ConnectionProfile(driverID: "postgres", name: "A"), other = ConnectionProfile(driverID: "postgres", name: "B")
        other.sortOrder = 1
        try store.save(chosen)
        try store.save(other)
        chosen.writeConfirmation = stored
        try store.save(chosen)
        #expect(try store.allProfiles().map(\.protection.chosenConfirmation) == [level, nil])
    }

    @Test func theModeIsReadBackAndReachesTheConnection() throws {
        let store = try BerryStore(path: ":memory:")
        var profile = ConnectionProfile(driverID: "postgres", name: "Shop")
        #expect(!profile.isReadOnly)
        profile.isReadOnly = true
        try store.save(profile)
        let saved = try #require(try store.allProfiles().first)
        #expect(saved.protection.isReadOnly)
        #expect(saved.makeConfig(password: nil).isReadOnly)
    }

    /// Off for a connection saved before there was the option, which
    /// `connectionsOfAnEarlierVersionKeepEveryValue` holds.
    @Test func theNeedForTheOwnerIsReadBack() throws {
        let store = try BerryStore(path: ":memory:")
        var profile = ConnectionProfile(driverID: "postgres", name: "Shop")
        #expect(!profile.asksForOwner)
        profile.asksForOwner = true
        profile.writeConfirmation = WriteConfirmation.never.rawValue
        try store.save(profile)
        let saved = try #require(try store.allProfiles().first)
        #expect(saved.protection == ConnectionProtection(confirmation: .never, asksForOwner: true))
        #expect(saved.protection.confirmation == .everyWrite)
    }

    /// The last migrations of version 1.2.2 and of the build before labels
    /// had names.
    @Test(arguments: ["v38-file-bookmarks", "v42-query-replay-plan-kind"])
    func connectionsOfAnEarlierVersionKeepEveryValue(version: String) throws {
        let queue = try DatabaseQueue(path: ":memory:", configuration: BerryStoreMigrationRecoveryTests.configuration)
        try BerryStore.migrator.migrate(queue, upTo: version)
        try queue.write { db in
            for (index, color) in ["production", nil, "blue"].enumerated() {
                try db.execute(
                    sql: """
                    INSERT INTO connection_profile
                        (id, driverID, name, groupName, envColor, sortOrder, createdAt, tlsMode, sshEnabled, historyEnabled, elasticsearchAPIKeyEnabled)
                    VALUES (?, 'postgres', ?, 'Production', ?, ?, ?, 'prefer', 0, 1, 0)
                    """,
                    arguments: [UUID(), "c\(index)", color, index, Date(timeIntervalSince1970: 1_700_000_000)]
                )
            }
        }
        let rows = "SELECT * FROM connection_profile ORDER BY sortOrder"
        let before = try queue.read { try Row.fetchAll($0, sql: rows) }
        try BerryStore.migrator.migrate(queue)

        let after = try queue.read { try Row.fetchAll($0, sql: rows) }
        for (old, new) in zip(before, after) {
            for (column, value) in old { #expect(new[column] as DatabaseValue == value, "\(column)") }
        }
        let profiles = try queue.read { try ConnectionProfile.fetchAll($0, sql: rows) }
        #expect(profiles.map(\.protection) == [
            ConnectionProtection(isProduction: true), ConnectionProtection(), ConnectionProtection(),
        ])
    }
}
