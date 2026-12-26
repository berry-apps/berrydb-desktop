import BerryDriverKit
import BerryDriverMySQL
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

extension ChangeSetTests {
    /// Saves `changes` on a session of MySQL that answers as `replies` say,
    /// and returns what was sent besides the probe for a transaction.
    private func save(_ changes: ChangeSet, replies: [RecordedConnection.Reply]) async -> (error: (any Error)?, statements: [String]) {
        let dialect = MySQLDriver.dialect
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(dialect.transactions)] + replies)
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .mysql, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: dialect,
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        do {
            _ = try await changes.apply(on: session)
            return (nil, connection.statementsWithoutProbe)
        } catch {
            return (error, connection.statementsWithoutProbe)
        }
    }

    /// A row with the time `at`, for a grid whose rows were read in `zones`.
    private func insert(_ at: String, readIn zones: Set<String>) -> ChangeSet {
        var changes = ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"], catalogTypes: ["id": "int", "at": "timestamp"])
        changes.timestampZones = zones
        changes.stageInsert(values: ["id": .int(1), "at": .text(at)])
        return changes
    }

    /// In UTC and at an offset the rows are moments, so nothing says in which
    /// zone a time without one was read.
    @Test func aZeroDateIsSavedInAnyTimeZone() async {
        let zone = RecordedConnection.Reply.rows(" AS zone", columns: ["zone"], rows: [[.text("+00:00")]])
        for zero in ["0000-00-00T00:00:00", "0000-00-00 00:00:00"] {
            let saved = await save(insert(zero, readIn: [""]), replies: [zone])
            #expect(saved.error == nil, "\(String(describing: saved.error))")
            #expect(saved.statements.contains { $0.hasPrefix("INSERT") })
        }

        var byKey = ChangeSet(table: TableRef(name: "t"), pkColumns: ["at"], catalogTypes: ["at": "timestamp"])
        byKey.timestampZones = [""]
        byKey.stageDelete(pk: ["at": .text("0000-00-00 00:00:00")])
        #expect(await save(byKey, replies: [zone]).error == nil)

        let time = await save(insert("2024-03-04T10:00:00", readIn: [""]), replies: [zone])
        #expect(time.error is TimeZoneChangedError)
        #expect(!time.statements.contains { $0.hasPrefix("INSERT") })
    }
}
