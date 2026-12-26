import BerryDriverKit
import BerryDriverMySQL
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

extension ChangeSetTests {
    private static func session(on connection: RecordedConnection) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .mysql, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: MySQLDriver.dialect,
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
    }

    /// Saves `changes` on a session of MySQL that answers as `replies` say,
    /// and returns what was sent besides the probe for a transaction.
    private func save(_ changes: ChangeSet, replies: [RecordedConnection.Reply]) async -> (error: (any Error)?, statements: [String]) {
        let dialect = MySQLDriver.dialect
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(dialect.transactions)] + replies)
        let session = Self.session(on: connection)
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

    private static func zone(_ name: String, system: String = "UTC") -> RecordedConnection.Reply {
        .rows(" AS zone", columns: ["zone", "system_zone"], rows: [[.text(name), .text(system)]])
    }

    /// The question for the other moment of a time.
    private static let count = "SELECT COUNT(*) FROM (SELECT CAST("
    private static let neverTwice = RecordedConnection.Reply.rows(count, columns: ["time0"], rows: [[.int(0)]])

    /// Only a region has hours that come twice. A server that does not tell
    /// its zone is not asked either.
    @Test func onlyTheSessionOfARegionIsAskedForAnHourThatComesTwice() async {
        let moment = insert("2024-03-04T10:00:00+00:00", readIn: [])
        let refused = DriverError.queryFailed(message: "Unknown system variable 'time_zone'", code: 1193)
        let cases: [(reply: RecordedConnection.Reply, isAsked: Bool)] = [
            (Self.zone("+00:00"), false), (Self.zone("-03:30"), false), (Self.zone("SYSTEM"), false),
            (Self.zone("SYSTEM", system: "CET"), true), (Self.zone("Europe/Berlin"), true),
            (.fails(" AS zone", with: refused), false),
        ]
        for (index, (reply, isAsked)) in cases.enumerated() {
            let saved = await save(moment, replies: [reply, Self.neverTwice])
            #expect(saved.error == nil, "\(index): \(String(describing: saved.error))")
            #expect(saved.statements.contains { $0.contains(Self.count) } == isAsked, "\(index)")
            #expect(saved.statements.count { $0.contains(" AS zone") } == 1, "\(index)")
        }

        let stopped = await save(moment, replies: [.fails(" AS zone", with: DriverError.connectionLost("gone"))])
        #expect(stopped.error != nil)
        #expect(!stopped.statements.contains { $0.hasPrefix("INSERT") })
    }

    /// With the old zone back the same change set is saved, so nothing that
    /// was staged is lost.
    @Test func aSaveInAnotherTimeZoneNamesTheOldOne() async {
        let changes = insert("2024-03-04T10:00:00", readIn: ["Europe/Berlin"])
        let refused = await save(changes, replies: [Self.zone("+00:00"), Self.neverTwice])
        #expect(refused.error as? TimeZoneChangedError == TimeZoneChangedError(zone: "Europe/Berlin"))
        #expect(await save(changes, replies: [Self.zone("Europe/Berlin"), Self.neverTwice]).error == nil)

        let unknown: [Set<String>] = [[""], ["Europe/Berlin", "+00:00"]]
        for zones in unknown {
            let changes = insert("2024-03-04T10:00:00", readIn: zones)
            let refused = await save(changes, replies: [Self.zone("+00:00"), Self.neverTwice])
            #expect(refused.error as? TimeZoneChangedError == TimeZoneChangedError(), "\(zones)")
        }
        #expect(TimeZoneChangedError(zone: "").zone == nil && TimeZoneChangedError(zone: "a'; DROP TABLE t").zone == nil)
    }

    /// An import asks for the zone once and not with each batch.
    @Test func anImportInOneOffsetAsksForNoHour() async throws {
        let mapping = [CSVImporter.ColumnMapping(csvIndex: 0, tableColumn: "at", catalogType: "timestamp")]
        let records = (1...3).map { CSVParser.Record(line: $0, fields: ["2024-03-04T10:00:0\($0)Z"]) }
        for (name, isAsked) in [("+07:00", false), ("Europe/Berlin", true)] {
            let noTransaction = RecordedConnection.Reply.noTransactionIsOpen(MySQLDriver.dialect.transactions)
            let replies: [RecordedConnection.Reply] = [noTransaction, Self.zone(name), Self.neverTwice]
            let connection = RecordedConnection(matching: .contains, replies: replies)
            let session = Self.session(on: connection)
            defer { SessionStateTracker.shared.forget(sessionID: session.id) }
            _ = try await CSVImporter.import(
                records: records, into: TableRef(name: "t"), mapping: mapping, batchSize: 1, on: session
            )
            #expect(connection.statements.count { $0.contains(" AS zone") } == 1, "\(name)")
            #expect(connection.statements.count { $0.contains(Self.count) } == (isAsked ? 3 : 0), "\(name)")
            #expect(connection.statements.count { $0.hasPrefix("INSERT") } == 3, "\(name)")
        }
    }

    /// In UTC and at an offset the rows are moments, so nothing says in which
    /// zone a time without one was read.
    @Test func aZeroDateIsSavedInAnyTimeZone() async {
        let zone = Self.zone("+00:00")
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
