import BerryDriverKit
import BerryDriverMySQL
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// `TIMESTAMP(6)` and `DATETIME(6)` values read from MySQL or MariaDB and
/// written back through `ChangeSet` in a session whose `time_zone` is
/// `+07:00`, on every server of `TestServer.mysqlFamily`.
///
/// The server converts a `TIMESTAMP` to the session's time zone when it
/// sends it and from that zone when it reads a literal
/// (https://dev.mysql.com/doc/refman/8.4/en/datetime.html), and the driver
/// takes the wall-clock time it receives as UTC, so the literal is written
/// without an offset and the same text lands on the same instant. Six
/// fraction digits keep the microseconds, so a key compared with the
/// literal matches its row. The values are compared on the server.
@Suite("MySQL timestamps in a non-UTC session", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLTemporalLiteralTests {
    @Test(arguments: TestServer.mysqlFamily)
    func timestampsWithMicrosecondsRoundTripInNonUTCSession(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: .mysql, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let name = "berry_tz_\(String(UUID().uuidString.prefix(8)).lowercased())"
        let table = TableRef(name: name)
        var failure: (any Error)?
        do {
            _ = try await MySQLBackslash.rows("SET time_zone = '+07:00'", on: session)
            _ = try await MySQLBackslash.rows(
                "CREATE TABLE `\(name)` (id INT PRIMARY KEY, at TIMESTAMP(6) NULL, wall DATETIME(6) NULL, day DATE NULL, note VARCHAR(20) NULL)",
                on: session
            )
            _ = try await MySQLBackslash.rows(
                """
                INSERT INTO `\(name)` (id, at, wall, day)
                VALUES (1, '2024-03-10 23:30:00.123456', '2024-03-10 23:30:00.123456', '2024-03-10')
                """,
                on: session
            )
            let read = try await MySQLBackslash.rows("SELECT at, wall, day FROM `\(name)` WHERE id = 1", on: session)
            let row = try #require(read.first)

            var insert = ChangeSet(table: table, pkColumns: ["id"])
            insert.stageInsert(values: ["id": .int(2), "at": row[0], "wall": row[1], "day": row[2]])
            try await insert.apply(on: session)
            let same = try await MySQLBackslash.rows(
                """
                SELECT a.at = b.at, a.wall = b.wall, a.day = b.day,
                       CAST(b.at AS CHAR), CAST(b.wall AS CHAR), UNIX_TIMESTAMP(a.at) = UNIX_TIMESTAMP(b.at)
                FROM `\(name)` a, `\(name)` b WHERE a.id = 1 AND b.id = 2
                """,
                on: session
            )
            let compared = try #require(same.first)
            #expect(compared.map(\.displayString) == ["1", "1", "1", "2024-03-10 23:30:00.123456", "2024-03-10 23:30:00.123456", "1"],
                    "\(server.label): \(compared)")

            // The copy has the same values, and a key is to find one row.
            _ = try await MySQLBackslash.rows("DELETE FROM `\(name)` WHERE id = 2", on: session)
            for (index, column) in ["at", "wall", "day"].enumerated() {
                var update = ChangeSet(table: table, pkColumns: [column])
                update.stageUpdate(pk: [column: row[index]], column: "note", value: .text("by \(column)"))
                try await update.apply(on: session)
                let note = try await MySQLBackslash.rows("SELECT note FROM `\(name)` WHERE id = 1", on: session)
                #expect(note.first?.first == .text("by \(column)"), "\(server.label): update keyed by \(column)")
            }

            // An UPDATE also compares an edited column with what was read.
            let types = ["at": "timestamp(6)", "wall": "datetime(6)", "day": "date"]
            for (index, column) in ["at", "wall", "day"].enumerated() {
                var update = ChangeSet(table: table, pkColumns: ["id"], catalogTypes: types)
                update.stageUpdate(pk: ["id": .int(1)], column: column, value: .null, original: row[index])
                #expect(update.uncomparedColumns(dialect: session.dialect).isEmpty)
                try await update.apply(on: session)
            }
        } catch {
            failure = error
        }
        _ = try? await MySQLBackslash.rows("DROP TABLE IF EXISTS `\(name)`", on: session)
        await manager.close(session.id)
        if let failure { throw failure }
    }
}
