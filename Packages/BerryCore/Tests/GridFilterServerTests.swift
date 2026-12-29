import BerryDriverKit
import BerryDriverLibSQL
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryDriverDynamoDB

/// The `=`, `<>`, `contains` and `startsWith` filters of the grid, run
/// against a table whose rows hold every character a literal or a pattern
/// could misread: a quote, a backslash, `%`, `_`, `[` and text outside
/// ASCII. The rows `505`, `axb` and `a` are the ones a live wildcard would
/// also match for `50%`, `a_b` and `[a]`.
enum GridFilterCheck {
    static let values = [
        "it's", #"C:\dir\"#, #"x\y"#, "50%", "505", "a_b", "axb", "[a]", "a", "!q", "Đặng", "日本語",
    ]

    private static let patterns: [(op: FilterBuilder.Operator, value: String, matches: [String])] = [
        (.contains, "'", ["it's"]),
        (.contains, #"\"#, [#"C:\dir\"#, #"x\y"#]),
        (.startsWith, #"C:\"#, [#"C:\dir\"#]),
        (.contains, #"dir\"#, [#"C:\dir\"#]),
        (.contains, "%", ["50%"]),
        (.startsWith, "50%", ["50%"]),
        (.contains, "a_b", ["a_b"]),
        (.startsWith, "a_", ["a_b"]),
        (.contains, "[a]", ["[a]"]),
        (.startsWith, "[", ["[a]"]),
        (.contains, "!", ["!q"]),
        (.contains, "ặn", ["Đặng"]),
        (.startsWith, "日本", ["日本語"]),
    ]

    /// Expects each filter to return the rows that hold the typed text and
    /// no other. `context` names the case in a failure.
    static func expectTypedText(
        column: String, of table: TableRef, on session: Session, context: String = ""
    ) async throws {
        for value in values {
            try await expect(.equals, value, [value], column: column, of: table, on: session, context: context)
        }
        for value in [#"C:\dir\"#, "50%", "Đặng"] {
            let others = values.filter { $0 != value }
            try await expect(.notEquals, value, others, column: column, of: table, on: session, context: context)
        }
        for (op, value, matches) in patterns {
            try await expect(op, value, matches, column: column, of: table, on: session, context: context)
        }
    }

    private static func expect(
        _ op: FilterBuilder.Operator, _ value: String, _ matches: [String],
        column: String, of table: TableRef, on session: Session, context: String
    ) async throws {
        let filter = FilterBuilder.whereClause(
            [FilterBuilder.Condition(column: column, op: op, value: value)], dialect: session.dialect
        )
        let sql = session.dialect.select(from: table, whereClause: filter, orderBy: nil, limit: nil)
        do {
            let found = try await texts(of: column, sql, on: session)
            #expect(found.sorted() == matches.sorted(), "\(context) \(filter)")
        } catch {
            Issue.record("\(context) \(filter) failed: \(error)")
        }
    }

    /// The text of `column` in every row `sql` returns.
    static func texts(of column: String, _ sql: String, on session: Session) async throws -> [String] {
        var index: Int?
        var texts: [String] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            switch event {
            case .columns(let columns):
                index = columns.firstIndex { $0.name == column }
            case .rows(let batch):
                let index = try #require(index, "\(sql) returned no column \(column)")
                for row in batch {
                    guard case .text(let text) = row[index] else {
                        throw ConformanceFailure("\(sql) returned \(row[index]), which is not text")
                    }
                    texts.append(text)
                }
            case .complete:
                break
            }
        }
        return texts
    }

    /// Opens `config`, fills a table with `values` in the column `v` of the
    /// type `type`, and runs `body`. The table is dropped however it ends.
    static func withTable(
        _ config: ConnectionConfig, type: String, options: String = "",
        _ body: (Session, TableRef) async throws -> Void
    ) async throws {
        let manager = ConnectionManager()
        let session = try await manager.open(config)
        let table = TableRef(name: "berry_filter_\(String(UUID().uuidString.prefix(8)).lowercased())")
        var failure: (any Error)?
        do {
            try await run("CREATE TABLE \(table.name) (v \(type))\(options)", on: session)
            let rows = values.map { "(\(session.dialect.stringLiteral($0)))" }.joined(separator: ", ")
            try await run("INSERT INTO \(table.name) (v) VALUES \(rows)", on: session)
            try await body(session, table)
        } catch {
            failure = error
        }
        try? await run("DROP TABLE IF EXISTS \(table.name)", on: session)
        await manager.close(session.id)
        if let failure { throw failure }
    }

    static func run(_ sql: String, on session: Session) async throws {
        for try await _ in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {}
    }

    static func config(_ driver: DriverID, _ server: TestServer) -> ConnectionConfig {
        ConnectionConfig(
            driver: driver, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
    }
}

@Suite("Grid filter on SQLite")
struct SQLiteGridFilterTests {
    @Test func filtersMatchTheTypedText() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        try await GridFilterCheck.withTable(.sqlite(path: ":memory:"), type: "TEXT") { session, table in
            try await GridFilterCheck.expectTypedText(column: "v", of: table, on: session)
        }
    }
}

@Suite("Grid filter on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresGridFilterTests {
    @Test(arguments: TestServer.postgresFamily)
    func filtersMatchTheTypedText(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        try await GridFilterCheck.withTable(GridFilterCheck.config(.postgres, server), type: "TEXT") { session, table in
            try await GridFilterCheck.expectTypedText(column: "v", of: table, on: session, context: server.label)
        }
    }
}

/// MySQL and MariaDB, with a backslash as the escape character of a string,
/// the default, and without one: `NO_BACKSLASH_ESCAPES` also takes away the
/// escape character `LIKE` has when no `ESCAPE` clause names another
/// (https://dev.mysql.com/doc/refman/8.4/en/string-comparison-functions.html#operator_like).
@Suite("Grid filter on MySQL", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLGridFilterTests {
    @Test(arguments: TestServer.mysqlFamily)
    func filtersMatchTheTypedText(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        try await GridFilterCheck.withTable(
            GridFilterCheck.config(.mysql, server), type: "VARCHAR(50)", options: " DEFAULT CHARSET = utf8mb4"
        ) { session, table in
            try await GridFilterCheck.expectTypedText(column: "v", of: table, on: session, context: server.label)
            try await GridFilterCheck.run(
                "SET SESSION sql_mode = CONCAT(@@SESSION.sql_mode, ',NO_BACKSLASH_ESCAPES')", on: session
            )
            try await GridFilterCheck.expectTypedText(
                column: "v", of: table, on: session, context: "\(server.label) NO_BACKSLASH_ESCAPES"
            )
        }
    }
}

@Suite("Grid filter on libSQL", .enabled(if: LibSQLTestServer.libsql != nil), .oneAtATimeOnLibSQL)
struct LibSQLGridFilterTests {
    @Test func filtersMatchTheTypedText() async throws {
        DriverRegistry.register(LibSQLDriver.self)
        let server = try #require(LibSQLTestServer.libsql)
        let config = ConnectionConfig.libsql(
            host: "http://\(server.host):\(server.port)", port: server.port, authToken: server.authToken, tlsMode: .disable
        )
        try await GridFilterCheck.withTable(config, type: "TEXT") { session, table in
            try await GridFilterCheck.expectTypedText(column: "v", of: table, on: session)
        }
    }
}

@Suite("Grid filter on DynamoDB", .enabled(if: DynamoDBTestServer.dynamodb != nil))
struct DynamoDBGridFilterTests {
    /// Each item holds its value both in the partition key `id` and in the
    /// attribute `v`, so the filters run on a key and on a plain attribute.
    /// The items are written through the DynamoDB API, not as PartiQL text.
    @Test func filtersMatchTheTypedText() async throws {
        try await withTable { session, table in
            for column in ["id", "v"] {
                try await GridFilterCheck.expectTypedText(column: column, of: table, on: session)
            }
        }
    }

    /// Why `PartiQLDialect` writes no `LIKE`: the server refuses it.
    @Test func likeIsRefused() async throws {
        try await withTable { session, table in
            await #expect(throws: DriverError.self) {
                try await GridFilterCheck.run(
                    "SELECT * FROM \"\(table.name)\" WHERE \"v\" LIKE '%a%'", on: session
                )
            }
        }
    }

    func withTable(_ body: (Session, TableRef) async throws -> Void) async throws {
        DriverRegistry.register(DynamoDBDriver.self)
        let server = try #require(DynamoDBTestServer.dynamodb)
        let table = TableRef(name: "berry_filter_\(UUID().uuidString.prefix(8))")
        try await call(server, "CreateTable", [
            "TableName": table.name, "BillingMode": "PAY_PER_REQUEST",
            "AttributeDefinitions": [["AttributeName": "id", "AttributeType": "S"]],
            "KeySchema": [["AttributeName": "id", "KeyType": "HASH"]],
        ])
        let manager = ConnectionManager()
        var opened: Session?
        var failure: (any Error)?
        do {
            for value in GridFilterCheck.values {
                try await call(server, "PutItem", [
                    "TableName": table.name, "Item": ["id": ["S": value], "v": ["S": value]],
                ])
            }
            let session = try await manager.open(ConnectionConfig(
                driver: .dynamodb, name: "grid-filter", host: server.host, port: server.port, tlsMode: .disable,
                awsAccessKeyID: Self.accessKeyID, awsSecretAccessKey: Self.secretAccessKey, awsRegion: Self.region
            ))
            opened = session
            try await body(session, table)
        } catch {
            failure = error
        }
        if let opened { await manager.close(opened.id) }
        try? await call(server, "DeleteTable", ["TableName": table.name])
        if let failure { throw failure }
    }

    // dynamodb-local accepts any well-formed credentials.
    private static let accessKeyID = "fakeAccessKeyId"
    private static let secretAccessKey = "fakeSecretAccessKey"
    private static let region = "us-east-1"

    private func call(_ server: DynamoDBTestServer, _ target: String, _ body: [String: Any]) async throws {
        let url = try #require(URL(string: "http://\(server.host):\(server.port)/"))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-amz-json-1.0", forHTTPHeaderField: "Content-Type")
        request.setValue("DynamoDB_20120810.\(target)", forHTTPHeaderField: "X-Amz-Target")
        let data = try JSONSerialization.data(withJSONObject: body)
        request.httpBody = data
        SigV4Signer.sign(
            &request, body: data,
            credentials: .init(accessKeyID: Self.accessKeyID, secretAccessKey: Self.secretAccessKey),
            region: Self.region, service: "dynamodb"
        )
        let (response, status) = try await URLSession.shared.data(for: request)
        guard let http = status as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ConformanceFailure("\(target) failed: \(String(decoding: response, as: UTF8.self))")
        }
    }
}
