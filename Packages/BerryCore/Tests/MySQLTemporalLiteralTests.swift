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
/// (https://dev.mysql.com/doc/refman/8.4/en/datetime.html). The driver knows
/// that zone and reads the moment, and the literal is written so that a
/// session of any zone stores the same one. Six fraction digits keep the
/// microseconds, so a key compared with the literal matches its row. The
/// values are compared on the server.
@Suite("MySQL timestamps in a non-UTC session", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLTemporalLiteralTests {
    /// The driver reads the zone with the database, which it does after the
    /// first SELECT.
    private static func setZone(_ zone: String, on session: Session) async throws {
        _ = try await MySQLBackslash.rows("SET time_zone = '\(zone)'", on: session)
        _ = try await MySQLBackslash.rows("SELECT 1", on: session)
    }

    /// What an empty result says of the times it would have.
    private static func tellsMoments(_ sql: String, on session: Session) async throws -> Bool {
        try await stats(of: sql, on: session).showsTimestampsInUTC
    }

    private static func stats(of sql: String, on session: Session) async throws -> QueryStats {
        var found = QueryStats(rowsAffected: nil, duration: .zero)
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            if case .complete(let stats) = event { found = stats }
        }
        return found
    }

    /// The question for the zone does not run between two statements of the
    /// user, and the session of a region has none.
    @Test(arguments: TestServer.mysqlFamily)
    func theZoneIsReadWithoutAStatementOfItsOwn(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: .mysql, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let name = "berry_tz_\(String(UUID().uuidString.prefix(8)).lowercased())"
        var failure: (any Error)?
        do {
            _ = try await MySQLBackslash.rows("CREATE TABLE `\(name)` (at TIMESTAMP NULL, note INT NULL)", on: session)
            _ = try await MySQLBackslash.rows("INSERT INTO `\(name)` VALUES ('2024-03-04 10:00:00', 1), ('2024-03-04 10:00:00', 1)", on: session)
            _ = try await MySQLBackslash.rows("SET time_zone = '+00:00'", on: session)
            _ = try await MySQLBackslash.rows("UPDATE `\(name)` SET at = '2024-03-04 03:00:00', note = 2", on: session)
            #expect(try await MySQLBackslash.rows("SELECT ROW_COUNT()", on: session) == [[.int(2)]], "\(server.label)")
            let select = "SELECT at FROM `\(name)` LIMIT 1"
            let known = try await MySQLBackslash.rows(select, on: session)
            #expect(known.first?.first?.displayString == "2024-03-04T03:00:00.000Z", "\(server.label)")
            #expect(try await Self.tellsMoments("\(select) OFFSET 9", on: session), "\(server.label)")
            _ = try await MySQLBackslash.rows("SET time_zone = 'Asia/Ho_Chi_Minh'", on: session)
            for _ in 1...2 {
                let sent = try await MySQLBackslash.rows(select, on: session)
                #expect(sent.first?.first?.displayString == "2024-03-04T10:00:00.000", "\(server.label)")
                #expect(try await !Self.tellsMoments("\(select) OFFSET 9", on: session), "\(server.label)")
            }
        } catch {
            failure = error
        }
        _ = try? await MySQLBackslash.rows("DROP TABLE IF EXISTS `\(name)`", on: session)
        await manager.close(session.id)
        if let failure { throw failure }
    }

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
            try await Self.setZone("+07:00", on: session)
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
            #expect(row.map(\.displayString) == ["2024-03-10T16:30:00.123456Z", "2024-03-10T23:30:00.123456", "2024-03-10"],
                    "\(server.label): \(row)")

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

    /// In Berlin 02:30 came twice on 2024-10-27, at 00:30 and at 01:30 UTC,
    /// and the server sends the same text for both rows. The images of the
    /// test servers load the tables of time zones.
    @Test(arguments: TestServer.mysqlFamily)
    func anHourThatComesTwiceIsNotTakenForTheOther(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: .mysql, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let name = "berry_tz_\(String(UUID().uuidString.prefix(8)).lowercased())"
        let types = ["at": "timestamp", "note": "varchar(40)"]
        let empty = ChangeSet(table: TableRef(name: name), pkColumns: ["at"], catalogTypes: types)
        var failure: (any Error)?
        do {
            _ = try await MySQLBackslash.rows("SET time_zone = '+00:00'", on: session)
            _ = try await MySQLBackslash.rows("CREATE TABLE `\(name)` (at TIMESTAMP NOT NULL PRIMARY KEY, note VARCHAR(40) NULL)", on: session)
            _ = try await MySQLBackslash.rows(
                "INSERT INTO `\(name)` VALUES ('2024-10-27 00:30:00', 'a'), ('2024-10-27 01:30:00', 'b'), ('2024-10-27 02:30:00', 'c')", on: session
            )
            _ = try await MySQLBackslash.rows("SET time_zone = 'Europe/Berlin'", on: session)
            let read = try await MySQLBackslash.rows("SELECT at FROM `\(name)` ORDER BY note", on: session).compactMap(\.first)
            #expect(read.map(\.displayString) == ["2024-10-27T02:30:00.000", "2024-10-27T02:30:00.000", "2024-10-27T03:30:00.000"])

            var refused: [ChangeSet] = []
            for key in read.prefix(2) {
                var update = empty, delete = empty
                update.stageUpdate(pk: ["at": key], column: "note", value: .text("x"))
                delete.stageDelete(pk: ["at": key])
                refused += [update, delete]
            }
            for value in ["2024-10-27T00:30:00+00:00", "2024-10-27T01:30:00+00:00", "2024-10-27T02:30:00"] {
                var insert = empty
                insert.stageInsert(values: ["at": .text(value)])
                refused.append(insert)
            }
            for changes in refused {
                await #expect(throws: RepeatedHourError.self, "\(server.label): \(changes.changes)") { try await changes.apply(on: session) }
            }

            let record = CSVParser.Record(line: 4, fields: ["2024-10-27T00:30:00Z"])
            let mapping = [CSVImporter.ColumnMapping(csvIndex: 0, tableColumn: "at", catalogType: "timestamp")]
            await #expect(throws: RepeatedHourError(column: "at", value: record.fields[0], line: 4), "\(server.label)") {
                try await CSVImporter.import(records: [record], into: empty.table, mapping: mapping, on: session)
            }

            // In UTC the text of the first two rows is the key of the third.
            let select = "SELECT at FROM `\(name)`"
            #expect(try await Self.stats(of: select, on: session).timestampZones == ["Europe/Berlin"], "\(server.label)")
            _ = try await MySQLBackslash.rows("SET time_zone = '+00:00'", on: session)
            // The first result after the SET is still without a zone.
            #expect(try await Self.stats(of: select, on: session).timestampZones == ["+00:00"], "\(server.label)")
            #expect(try await Self.stats(of: select, on: session).timestampZones == [], "\(server.label)")
            let others: [Set<String>] = [["Europe/Berlin"], [""], ["Europe/Berlin", "+00:00"]]
            for zones in others {
                var stale = refused[0]
                stale.timestampZones = zones
                let changes = stale
                let named = TimeZoneChangedError(zone: zones.count == 1 ? zones.first : nil)
                await #expect(throws: named, "\(server.label): \(zones)") { try await changes.apply(on: session) }
            }

            // A zero date is the same in each zone. Not every mode takes it.
            _ = try await MySQLBackslash.rows("SET sql_mode = ''", on: session)
            var zero = empty
            zero.timestampZones = [""]
            zero.stageInsert(values: ["at": .text("0000-00-00T00:00:00"), "note": .text("zero")])
            try await zero.apply(on: session)
            let zeroRow = try await MySQLBackslash.rows("SELECT at FROM `\(name)` WHERE note = 'zero'", on: session)
            let zeroKey = try #require(zeroRow.first?.first)
            var gone = empty
            gone.timestampZones = [""]
            gone.stageDelete(pk: ["at": zeroKey])
            try await gone.apply(on: session)
            #expect(try await MySQLBackslash.rows("SELECT at FROM `\(name)` WHERE note = 'zero'", on: session).isEmpty, "\(server.label)")
            _ = try await MySQLBackslash.rows("SET time_zone = 'Europe/Berlin'", on: session)

            var allowed = empty
            allowed.timestampZones = ["Europe/Berlin"]
            allowed.stageUpdate(pk: ["at": read[2]], column: "note", value: .text("d"))
            // At 02:30 the clocks of Berlin went forward on the second day, so
            // there the literal has digits that its session never shows.
            for value in ["2024-10-27T03:30:00+00:00", "2024-03-31T01:30:00+00:00", "2024-03-31T02:30:00+00:00", "2024-07-01T10:00:00"] {
                allowed.stageInsert(values: ["at": .text(value), "note": .text(value)])
            }
            try await allowed.apply(on: session)
            let notes = try await MySQLBackslash.rows("SELECT note, CAST(UNIX_TIMESTAMP(at) AS CHAR) FROM `\(name)` ORDER BY at", on: session)
            #expect(notes.map { $0.compactMap(\.displayString) } == [
                ["2024-03-31T01:30:00+00:00", "1711848600"], ["2024-03-31T02:30:00+00:00", "1711852200"], ["2024-07-01T10:00:00", "1719820800"], ["a", "1729989000"],
                ["b", "1729992600"], ["d", "1729996200"], ["2024-10-27T03:30:00+00:00", "1729999800"],
            ], "\(server.label)")
        } catch {
            failure = error
        }
        _ = try? await MySQLBackslash.rows("DROP TABLE IF EXISTS `\(name)`", on: session)
        await manager.close(session.id)
        if let failure { throw failure }
    }

    /// A row copied as INSERT in one session and run in another one, a filter
    /// with the text that is shown, a key that was typed, and an imported
    /// file, each in a session of another zone.
    @Test(arguments: TestServer.mysqlFamily)
    func aMomentIsTheSameInEverySession(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: .mysql, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let name = "berry_tz_\(String(UUID().uuidString.prefix(8)).lowercased())"
        let table = TableRef(name: name)
        let shown = "2024-03-10T16:30:00.120Z"
        var failure: (any Error)?
        do {
            try await Self.setZone("+07:00", on: session)
            _ = try await MySQLBackslash.rows("CREATE TABLE `\(name)` (at TIMESTAMP(2) NOT NULL PRIMARY KEY, note VARCHAR(20) NULL)", on: session)
            _ = try await MySQLBackslash.rows("INSERT INTO `\(name)` VALUES ('2024-03-10 23:30:00.12', 'first')", on: session)
            let select = "SELECT at, note FROM `\(name)`"
            let row = try #require(try await MySQLBackslash.rows(select, on: session).first)
            #expect(row.first?.displayString == shown, "\(server.label): \(row)")
            let columns = ["at", "note"].map { ColumnMeta(name: $0, declaredType: "") }
            let insert = ClipboardFormatter.sqlInserts(table: table, columns: columns, rows: [row], dialect: session.dialect)

            let input = ColumnInput(catalogType: "timestamp(2)", driver: .mysql, isNullable: false).shownInUTC
            for zone in ["-05:30", "+00:00", "+07:00"] {
                try await Self.setZone(zone, on: session)
                _ = try await MySQLBackslash.rows("DELETE FROM `\(name)`", on: session)
                _ = try await MySQLBackslash.rows(insert.trimmingCharacters(in: CharacterSet(charactersIn: "; \n")), on: session)
                let stored = try await MySQLBackslash.rows("SELECT CAST(UNIX_TIMESTAMP(at) AS CHAR) FROM `\(name)`", on: session)
                #expect(stored == [[.text("1710088200.12")]], "\(server.label) \(zone): \(insert)")
                #expect(try await MySQLBackslash.rows(select, on: session) == [row], "\(server.label) \(zone)")

                for value in [shown, "2024-03-10 16:30:00.12", "2024-03-10 21:30:00.12+05:00"] {
                    let condition = FilterBuilder.Condition(column: "at", value: value)
                    let filter = FilterBuilder.whereClause([condition], dialect: session.dialect, inputs: ["at": input])
                    let found = try await MySQLBackslash.rows("\(select) WHERE \(filter)", on: session)
                    #expect(found == [row], "\(server.label) \(zone): \(filter)")
                }

                var changes = ChangeSet(table: table, pkColumns: ["at"], catalogTypes: ["at": "timestamp(2)", "note": "varchar(20)"])
                changes.stageUpdate(pk: ["at": .text("2024-03-10T16:30:00.12+00:00")], column: "note", value: .text(zone))
                changes.stageInsert(values: ["at": .text("2024-03-10T17:30:00+00:00")])
                try await changes.apply(on: session)
                let after = try await MySQLBackslash.rows("\(select) ORDER BY at", on: session)
                #expect(after.map { $0.map(\.displayString) } == [[shown, zone], ["2024-03-10T17:30:00.000Z", nil]], "\(server.label) \(zone)")

                func notes(_ op: FilterBuilder.Operator, _ value: String) async throws -> [String?] {
                    let condition = FilterBuilder.Condition(column: "at", op: op, value: value)
                    let filter = FilterBuilder.whereClause([condition], dialect: session.dialect, inputs: ["at": input])
                    let found = try await MySQLBackslash.rows("SELECT note FROM `\(name)` WHERE \(filter) ORDER BY at", on: session)
                    return found.map { $0.first?.displayString }
                }
                // Days that a TIMESTAMP cannot have, on both sides of it.
                let around: [(FilterBuilder.Operator, String)] = [
                    (.less, "2040-01-01"), (.greaterOrEqual, "1970-01-01"), (.less, "2200-01-01"),
                ]
                for (op, value) in around {
                    let found = try await notes(op, value)
                    #expect(found == [zone, nil], "\(server.label) \(zone): \(op) \(value)")
                }
                let none = try await notes(.less, "1970-01-01")
                #expect(none.isEmpty, "\(server.label) \(zone)")
                // MariaDB stores later ones from 11.5 on, where MySQL refuses.
                let later = "INSERT INTO `\(name)` VALUES (CONVERT_TZ(TIMESTAMP'2050-01-01 00:00:00', '+00:00', @@SESSION.time_zone), 'later')"
                if (try? await MySQLBackslash.rows(later, on: session)) != nil {
                    let found = try await notes(.equals, "2050-01-01")
                    #expect(found == ["later"], "\(server.label) \(zone)")
                }
            }

            // Only some servers run a comment with an exclamation mark, so the
            // values are left as the server sent them.
            let unknown = try await MySQLBackslash.rows("SELECT /*! ALL */ at, note FROM `\(name)` WHERE note IS NULL", on: session)
            #expect(unknown.first?.first?.displayString == "2024-03-11T00:30:00.000", "\(server.label): \(unknown)")
        } catch {
            failure = error
        }
        _ = try? await MySQLBackslash.rows("DROP TABLE IF EXISTS `\(name)`", on: session)
        await manager.close(session.id)
        if let failure { throw failure }
    }
}
