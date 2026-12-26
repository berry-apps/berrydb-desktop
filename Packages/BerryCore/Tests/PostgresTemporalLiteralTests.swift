import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Timestamps and dates read from PostgreSQL and written back through
/// `ChangeSet`, in a session whose `TimeZone` is not UTC, on every server of
/// `TestServer.postgresFamily`.
///
/// A `timestamptz` literal without an offset is read in the session's
/// `TimeZone` (https://www.postgresql.org/docs/current/datatype-datetime.html),
/// so a value written without one lands hours away from the one read. A
/// literal with three fraction digits drops the microseconds of a
/// `timestamp(6)`, so a key compared with it matches no row. A `date` decoded
/// as an instant at midnight UTC shows the day before in a zone west of UTC.
/// Each test writes the values it read and compares them on the server, so
/// the check does not depend on how the app decodes them.
@Suite("Postgres temporal literals in a non-UTC session", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresTemporalLiteralTests {
    private struct Fixture: Sendable {
        let manager: ConnectionManager
        let session: Session
        let table: String

        func close() async {
            _ = try? await PostgresTemporal.rows(#"DROP TABLE IF EXISTS "\#(table)""#, on: session)
            await manager.close(session.id)
        }
    }

    private func fixture(_ server: TestServer, timeZone: String) async throws -> Fixture {
        DriverRegistry.register(PostgresDriver.self)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: .postgres, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let table = "berry_tz_\(String(UUID().uuidString.prefix(8)).lowercased())"
        let fixture = Fixture(manager: manager, session: session, table: table)
        do {
            _ = try await PostgresTemporal.rows("SET TimeZone = '\(timeZone)'", on: session)
            _ = try await PostgresTemporal.rows(
                #"CREATE TABLE "\#(table)" (id int PRIMARY KEY, at timestamptz(6), wall timestamp(6), day date, note text)"#,
                on: session
            )
        } catch {
            await fixture.close()
            throw error
        }
        return fixture
    }

    /// A `timestamptz` and a `timestamp(6)` with microseconds, read and
    /// written back as a new row, equal the originals; each also matches
    /// its row when used as the key of an update.
    @Test(arguments: TestServer.postgresFamily)
    func timestampsWithMicrosecondsRoundTripInNonUTCSession(server: TestServer) async throws {
        let fixture = try await fixture(server, timeZone: "Asia/Ho_Chi_Minh")
        let table = TableRef(name: fixture.table)
        var failure: (any Error)?
        do {
            _ = try await PostgresTemporal.rows(
                #"""
                INSERT INTO "\#(fixture.table)" (id, at, wall, day)
                VALUES (1, '2024-03-10 23:30:00.123456+00', '2024-03-10 23:30:00.123456', '2024-03-10')
                """#,
                on: fixture.session
            )
            let read = try await PostgresTemporal.rows(
                #"SELECT at, wall, day FROM "\#(fixture.table)" WHERE id = 1"#, on: fixture.session
            )
            let row = try #require(read.first)
            #expect(row[0].isTimestamp(hasTimezone: true), "\(server.label): \(row[0])")
            #expect(row[1].isTimestamp(hasTimezone: false), "\(server.label): \(row[1])")
            #expect(row[2] == .date(DateComponents(year: 2024, month: 3, day: 10)), "\(server.label): \(row[2])")
            #expect(row.map(\.displayString) == ["2024-03-10T23:30:00.123456Z", "2024-03-10T23:30:00.123456", "2024-03-10"])

            var insert = ChangeSet(table: table, pkColumns: ["id"])
            insert.stageInsert(values: ["id": .int(2), "at": row[0], "wall": row[1], "day": row[2]])
            try await insert.apply(on: fixture.session)
            let same = try await PostgresTemporal.rows(
                #"""
                SELECT a.at = b.at, a.wall = b.wall, a.day = b.day, b.at::text, b.wall::text
                FROM "\#(fixture.table)" a, "\#(fixture.table)" b WHERE a.id = 1 AND b.id = 2
                """#,
                on: fixture.session
            )
            #expect(same.first?.prefix(3).map { $0 } == [.bool(true), .bool(true), .bool(true)], "\(server.label): \(same)")

            // What the grid shows is what a filter finds, though the session
            // is 7 hours ahead of it.
            for (index, type) in [(0, "timestamp with time zone"), (1, "timestamp without time zone")] {
                let column = ["at", "wall"][index]
                let input = ColumnInput(catalogType: type, driver: .postgres, isNullable: true)
                let shown = try #require(row[index].displayString)
                for typed in [shown, "2024-03-10 23:30:00.123456"] {
                    let filter = FilterBuilder.whereClause(
                        [FilterBuilder.Condition(column: column, value: typed)],
                        dialect: fixture.session.dialect, inputs: [column: input]
                    )
                    let found = try await PostgresTemporal.rows(
                        #"SELECT id FROM "\#(fixture.table)" WHERE \#(filter) ORDER BY id"#, on: fixture.session
                    )
                    #expect(found == [[.int(1)], [.int(2)]], "\(server.label): \(filter)")
                }
            }

            // The copy has the same values, and a key is to find one row.
            _ = try await PostgresTemporal.rows(#"DELETE FROM "\#(fixture.table)" WHERE id = 2"#, on: fixture.session)
            for (index, column) in ["at", "wall", "day"].enumerated() {
                var update = ChangeSet(table: table, pkColumns: [column])
                update.stageUpdate(pk: [column: row[index]], column: "note", value: .text("by \(column)"))
                try await update.apply(on: fixture.session)
                let note = try await PostgresTemporal.rows(
                    #"SELECT note FROM "\#(fixture.table)" WHERE id = 1"#, on: fixture.session
                )
                #expect(note.first?.first == .text("by \(column)"), "\(server.label): update keyed by \(column)")
            }

            // An UPDATE also compares an edited column with what was read.
            let types = ["at": "timestamp with time zone", "wall": "timestamp without time zone", "day": "date"]
            for (index, column) in ["at", "wall", "day"].enumerated() {
                var update = ChangeSet(table: table, pkColumns: ["id"], catalogTypes: types)
                update.stageUpdate(pk: ["id": .int(1)], column: column, value: .null, original: row[index])
                #expect(update.uncomparedColumns(dialect: fixture.session.dialect).isEmpty)
                try await update.apply(on: fixture.session)
            }
        } catch {
            failure = error
        }
        await fixture.close()
        if let failure { throw failure }
    }

    /// Pacific/Kiritimati is UTC+14, so a date taken as midnight UTC and
    /// shown in that zone, or written as a timestamp and read in it, moves
    /// to another day.
    @Test(arguments: TestServer.postgresFamily)
    func postgresDateRoundTripsInNonUTCSession(server: TestServer) async throws {
        let fixture = try await fixture(server, timeZone: "Pacific/Kiritimati")
        let table = TableRef(name: fixture.table)
        var failure: (any Error)?
        do {
            _ = try await PostgresTemporal.rows(
                #"INSERT INTO "\#(fixture.table)" (id, day) VALUES (1, '2024-01-01')"#, on: fixture.session
            )
            let read = try await PostgresTemporal.rows(
                #"SELECT day FROM "\#(fixture.table)" WHERE id = 1"#, on: fixture.session
            )
            let day = try #require(read.first?.first)
            #expect(day == .date(DateComponents(year: 2024, month: 1, day: 1)), "\(server.label): \(day)")
            #expect(day.displayString == "2024-01-01")

            var changes = ChangeSet(table: table, pkColumns: ["id"])
            changes.stageInsert(values: ["id": .int(2), "day": day])
            changes.stageUpdate(pk: ["id": .int(1)], column: "day", value: day)
            try await changes.apply(on: fixture.session)
            let stored = try await PostgresTemporal.rows(
                #"SELECT id, day::text FROM "\#(fixture.table)" ORDER BY id"#, on: fixture.session
            )
            #expect(stored == [[.int(1), .text("2024-01-01")], [.int(2), .text("2024-01-01")]], "\(server.label)")
        } catch {
            failure = error
        }
        await fixture.close()
        if let failure { throw failure }
    }
}

enum PostgresTemporal {
    static func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(
            sql, on: session, autoLimit: nil, recordHistory: false
        ) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }
}

fileprivate extension BerryValue {
    func isTimestamp(hasTimezone expected: Bool) -> Bool {
        if case .timestamp(_, let hasTimezone) = self { return hasTimezone == expected }
        return false
    }
}
