import BerryDriverKit
import BerryDriverTestKit
import Foundation
import NIOCore
import PostgresNIO
import Testing

@testable import BerryDriverPostgres

@Suite("Postgres times and enumerated values")
struct PostgresTimeDecodeTests {
    private func cell(_ type: PostgresDataType, _ write: (inout ByteBuffer) -> Void) -> PostgresCell {
        var buffer = ByteBuffer()
        write(&buffer)
        return PostgresCell(bytes: buffer, dataType: type, format: .binary, columnName: "c", columnIndex: 0)
    }

    private func text(_ type: PostgresDataType, _ count: Int64, west: Int32? = nil) -> BerryValue {
        PostgresDriverConnection.berryValue(from: cell(type) { buffer in
            buffer.writeInteger(count)
            if let west { buffer.writeInteger(west) }
        })
    }

    @Test func timesAreWrittenAsTheServerPrintsThem() {
        #expect(text(.time, 0) == .text("00:00:00"))
        #expect(text(.time, 86_400_000_000) == .text("24:00:00"))
        #expect(text(.time, 11_045_120_000) == .text("03:04:05.120"))
        #expect(text(.time, 11_045_000_001) == .text("03:04:05.000001"))
        #expect(text(.timetz, 11_045_000_000, west: -25_200) == .text("03:04:05+07:00"))
        #expect(text(.timetz, 11_045_000_000, west: 12_600) == .text("03:04:05-03:30"))
    }

    @Test func timestampsBeyondADateKeepEveryDigit() {
        for (type, zone) in [(PostgresDataType.timestamp, ""), (PostgresDataType.timestamptz, "Z")] {
            #expect(text(type, .max) == .text("infinity") && text(type, .min) == .text("-infinity"))
            // 2200-01-01 00:00:00.123457 and 1700-01-01 23:59:59.999999.
            #expect(text(type, 6_311_433_600_123_457) == .text("2200-01-01T00:00:00.123457" + zone))
            #expect(text(type, -9_466_934_400_000_001) == .text("1700-01-01T23:59:59.999999" + zone))
        }
        #expect(text(.timestamp, -64_464_465_600_000_000) == .text("0044-03-15 12:00:00 BC"))
        #expect(text(.timestamptz, -64_464_465_600_000_000) == .text("0044-03-15 12:00:00+00 BC"))
        // The counts next to the infinities.
        #expect(text(.timestamp, .min + 1) == .text("290279-12-22 19:59:05.224193 BC"))
        #expect(text(.timestamp, .max - 1) == .text("294277-01-09T04:00:54.775806"))
        guard case .timestamp = text(.timestamp, 1_500_000) else {
            Issue.record("A time of today is one that a Date holds")
            return
        }
    }

    @Test func aKnownTypeIsRead() {
        let mood = PostgresDataType(20_000)
        let sent = cell(mood) { $0.writeString("vui vẻ") }
        #expect(PostgresDriverConnection.berryValue(from: sent, textTypes: [20_000]) == .text("vui vẻ"))
        guard case .unknown = PostgresDriverConnection.berryValue(from: sent) else {
            Issue.record("A type that is not known has to stay its bytes")
            return
        }
    }
}

@Suite("Postgres enumerated values", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresEnumServerTests {
    private func connect(to server: TestServer) async throws -> PostgresDriverConnection {
        try await PostgresDriverConnection(config: ConnectionConfig(
            driver: .postgres, name: "enum", host: server.host, port: server.port, username: server.username,
            password: server.password, database: server.database
        ))
    }

    @Test(arguments: TestServer.postgresFamily)
    func valuesAreListedAndRead(server: TestServer) async throws {
        let connection = try await connect(to: server)
        let schema = "berry_enum_\(UUID().uuidString.prefix(8).lowercased())"
        do {
            _ = try await connection.queryAll("CREATE SCHEMA \(schema)")
            _ = try await connection.queryAll("CREATE TYPE \(schema).mood AS ENUM ('sad', 'it''s', 'a, b')")
            _ = try await connection.queryAll("ALTER TYPE \(schema).mood ADD VALUE 'first' BEFORE 'sad'")
            _ = try await connection.queryAll("CREATE DOMAIN \(schema).feeling AS \(schema).mood")
            _ = try await connection.queryAll("CREATE DOMAIN \(schema).price AS numeric(5,2)")
            _ = try await connection.queryAll("CREATE DOMAIN \(schema).discount AS \(schema).price")
            _ = try await connection.queryAll("CREATE TABLE \(schema).prices (id int, d \(schema).discount, m money)")
            _ = try await connection.queryAll("""
                CREATE TABLE \(schema).t (id int PRIMARY KEY, "Mood" \(schema).mood, f \(schema).feeling, x text, t time, z timetz, at timestamptz)
                """)
            _ = try await connection.queryAll("""
                INSERT INTO \(schema).t VALUES (1, 'it''s', 'first', 'x', '03:04:05.5', '03:04:05+07', 'infinity'), (2, NULL, NULL, NULL, NULL, NULL, '2200-01-01 00:00:00.123457+00')
                """)
            let ref = TableRef(database: schema, name: "t")
            let introspector = try #require(connection.introspector as? any ValueTypeReading)
            let values = ["first", "sad", "it's", "a, b"]
            let types = try await introspector.valueTypes(in: ref)
            for name in ["Mood", "f"] { #expect(types[name]?.labels == values) }
            #expect(types["f"]?.name == types["Mood"]?.name)
            #expect(types["x"] == ColumnValueType(name: "text"))
            let prices = try await introspector.valueTypes(in: TableRef(database: schema, name: "prices"))
            #expect(prices.mapValues(\.name) == ["id": "integer", "d": "numeric(5,2)", "m": "money(2)"])

            func rows(_ connection: PostgresDriverConnection) async throws -> [[BerryValue]] {
                var rows: [[BerryValue]] = []
                for try await event in connection.execute("SELECT \"Mood\", f, t, z, at FROM \(schema).t ORDER BY id") {
                    if case .rows(let batch) = event { rows += batch }
                }
                return rows
            }
            let expected: [[BerryValue]] = [
                [.text("it's"), .text("first"), .text("03:04:05.500"), .text("03:04:05+07:00"), .text("infinity")],
                [.null, .null, .null, .null, .text("2200-01-01T00:00:00.123457Z")],
            ]
            // The type is newer than the connection, which learns it from the
            // first result.
            _ = try await rows(connection)
            #expect(try await rows(connection) == expected)
            let later = try await connect(to: server)
            #expect(try await rows(later) == expected)
            await later.close()
        } catch {
            _ = try? await connection.queryAll("DROP SCHEMA IF EXISTS \(schema) CASCADE")
            throw error
        }
        _ = try await connection.queryAll("DROP SCHEMA \(schema) CASCADE")
        await connection.close()
    }
}
