import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverDynamoDB

/// Runs against a real dynamodb-local from `BERRYDB_TEST_DYNAMODB`
/// (`host:port`, see Tests/docker/compose.yml); skipped when the env var is
/// unset (see Tests/docker/compose.yml). dynamodb-local
/// accepts any non-empty SigV4 credentials — no real AWS account needed.
@Suite("DynamoDB driver conformance", .enabled(if: DynamoDBTestServer.dynamodb != nil))
struct DynamoDBConformanceTests {
    private var server: DynamoDBTestServer { DynamoDBTestServer.dynamodb! }

    private func makeConfig() -> ConnectionConfig {
        ConnectionConfig(
            driver: .dynamodb, name: "test", host: server.host, port: server.port, tlsMode: .disable,
            awsAccessKeyID: "fakeAccessKeyId", awsSecretAccessKey: "fakeSecretAccessKey", awsRegion: "us-east-1"
        )
    }

    private func makeConnection() async throws -> DynamoDBConnection {
        try await DynamoDBConnection(config: makeConfig())
    }

    private var fixtures: DynamoDBLiveFixtures { DynamoDBLiveFixtures(server: server) }

    private func createTable(name: String, partitionKey: String, sortKey: String? = nil) async throws {
        try await fixtures.createTable(name: name, partitionKey: partitionKey, sortKey: sortKey)
    }

    private func deleteTable(name: String) async {
        await fixtures.deleteTable(name: name)
    }

    @discardableResult
    private func rawCall(target: String, body: [String: Any]) async throws -> [String: Any] {
        try await fixtures.rawCall(target: target, body: body)
    }

    private func drain(
        _ stream: AsyncThrowingStream<ResultEvent, Error>
    ) async throws -> (columns: [ColumnMeta], rows: [[BerryValue]], stats: QueryStats?) {
        var columns: [ColumnMeta] = []
        var rows: [[BerryValue]] = []
        var stats: QueryStats?
        for try await event in stream {
            switch event {
            case .columns(let c): columns = c
            case .rows(let batch): rows += batch
            case .complete(let s): stats = s
            }
        }
        return (columns, rows, stats)
    }

 // MARK: DatabaseDriver entry point ("Test connection" expectation)

    @Test func driverConnectSucceedsAgainstAReachableServer() async throws {
        let driver = DynamoDBDriver()
        let connection = try await driver.connect(makeConfig())
        defer { Task { await connection.close() } }
        #expect(await connection.ping())
    }

    @Test func driverConnectFailsFastAgainstAnUnreachableHost() async throws {
        let driver = DynamoDBDriver()
        let badConfig = ConnectionConfig(
            driver: .dynamodb, name: "test", host: "127.0.0.1", port: 1, tlsMode: .disable,
            awsAccessKeyID: "x", awsSecretAccessKey: "x", awsRegion: "us-east-1"
        )
        await #expect(throws: DriverError.self) {
            _ = try await driver.connect(badConfig)
        }
    }

    // MARK: Write path — INSERT (rewritten)/UPDATE/DELETE round trip through ChangeSet's exact shape

    @Test func changeSetShapedInsertUpdateDeleteRoundTrip() async throws {
        let table = "berry_conf_\(UUID().uuidString.prefix(8))"
        try await createTable(name: table, partitionKey: "Artist", sortKey: "SongTitle")
        defer { Task { await deleteTable(name: table) } }

        let connection = try await makeConnection()
        defer { Task { await connection.close() } }
        let quotedTable = "\"\(table)\""

        // Exactly the shape ChangeSet.statements() generates (BerryCore, untouched) —
        // proves PartiQLInsertRewriter makes it work end-to-end against a real server.
        let insert = "INSERT INTO \(quotedTable) (\"Artist\", \"SongTitle\", \"Awards\") "
            + "VALUES ('Acme Band', 'PartiQL Rocks', 10)"
        _ = try await drain(connection.execute(insert))

        let select = "SELECT * FROM \(quotedTable) WHERE \"Artist\" = 'Acme Band' AND \"SongTitle\" = 'PartiQL Rocks'"
        let afterInsert = try await drain(connection.execute(select))
        #expect(afterInsert.rows.count == 1)
        #expect(afterInsert.columns.map(\.name).sorted() == ["Artist", "Awards", "SongTitle"])

        let update = "UPDATE \(quotedTable) SET \"Awards\" = 99 "
            + "WHERE \"Artist\" = 'Acme Band' AND \"SongTitle\" = 'PartiQL Rocks'"
        _ = try await drain(connection.execute(update))
        let afterUpdate = try await drain(connection.execute(select))
        let awardsIndex = afterUpdate.columns.firstIndex { $0.name == "Awards" }!
        #expect(afterUpdate.rows.first?[awardsIndex] == .int(99))

        let delete = "DELETE FROM \(quotedTable) WHERE \"Artist\" = 'Acme Band' AND \"SongTitle\" = 'PartiQL Rocks'"
        _ = try await drain(connection.execute(delete))
        let afterDelete = try await drain(connection.execute(select))
        #expect(afterDelete.rows.isEmpty)
    }

 /// Verified restriction: UPDATE/DELETE need
    /// the FULL primary key in WHERE — a partition-key-only condition on a
    /// table with a sort key is rejected. This is exactly why
    /// `DynamoDBIntrospector.tableDetail` marks BOTH key columns
    /// `isPrimaryKey: true`.
    @Test func updateWithoutFullPrimaryKeyIsRejected() async throws {
        let table = "berry_conf_\(UUID().uuidString.prefix(8))"
        try await createTable(name: table, partitionKey: "Artist", sortKey: "SongTitle")
        defer { Task { await deleteTable(name: table) } }

        let connection = try await makeConnection()
        defer { Task { await connection.close() } }
        let quotedTable = "\"\(table)\""

        await #expect(throws: DriverError.self) {
            _ = try await drain(connection.execute(
                "UPDATE \(quotedTable) SET \"Awards\" = 1 WHERE \"Artist\" = 'Acme Band'"
            ))
        }
    }

    // MARK: SELECT pagination — real NextToken round-trip against dynamodb-local

    /// The HTTP client's `limit` maps to ExecuteStatement's real page-size
    /// cap; forcing it small against a real server proves `NextToken`
    /// actually round-trips through dynamodb-local (the connection itself
    /// always uses batchSize=1000, too large to exercise multi-page
    /// pagination cheaply against a real server — that side of the loop is
    /// covered deterministically by `DynamoDBConnectionTests` with a stub).
    @Test func nextTokenPaginationRoundTripsAgainstARealServer() async throws {
        let table = "berry_conf_\(UUID().uuidString.prefix(8))"
        try await createTable(name: table, partitionKey: "ID")
        defer { Task { await deleteTable(name: table) } }

        let config = makeConfig()
        let client = try DynamoDBHTTPClient(config: config, session: HTTPDriverSession(session: URLSession(configuration: .ephemeral)))
        for i in 0..<5 {
            _ = try await client.executeStatement(
                "INSERT INTO \"\(table)\" VALUE {'ID': '\(i)'}", nextToken: nil, limit: nil, effect: .writes
            )
        }

        var allItems: [[String: Any]] = []
        var nextToken: String?
        var pages = 0
        repeat {
            let page = try await client.executeStatement(
                "SELECT * FROM \"\(table)\"", nextToken: nextToken, limit: 2, effect: .reads
            )
            allItems += page.items
            nextToken = page.nextToken
            pages += 1
        } while nextToken != nil
        #expect(allItems.count == 5)
        #expect(pages >= 3) // 5 items at 2/page -> at least 3 pages
    }

    /// Every page boundary of a paged read goes through a token the server
    /// made, with and without items filtered out of the pages, and the pages
    /// add up to what `execute` reads in one go.
    @Test(arguments: ["", #" WHERE "n" < 2000"#])
    func pagedReadsOfALargeTableAddUpToTheWholeResult(filter: String) async throws {
        let table = "berry_conf_\(UUID().uuidString.prefix(8))"
        try await createTable(name: table, partitionKey: "ID")
        defer { Task { await deleteTable(name: table) } }
        try await fixtures.putNumberedItems(table: table, partitionKey: "ID", count: 5000)
        let connection = try await makeConnection()
        defer { Task { await connection.close() } }
        let sql = "SELECT * FROM \"\(table)\"\(filter)"

        let whole = try await drain(connection.execute(sql))
        #expect(whole.rows.count == (filter.isEmpty ? 5000 : 2000))
        #expect(whole.stats?.resume == nil)

        // 700 is no divisor of the page size, so a read also starts in the
        // middle of a page.
        var paged: [[BerryValue]] = []
        var resume: PageCursor?
        var reads = 0
        repeat {
            let page = try await drain(connection.executePage(sql, rowBudget: 700, resume: resume))
            if reads == 0 {
                #expect(page.rows.count == 700)
                #expect(page.stats?.resume != nil)
            }
            #expect(page.rows.count <= 700)
            paged += page.rows
            resume = page.stats?.resume
            reads += 1
        } while resume != nil && reads < 20
        #expect(resume == nil)
        #expect(paged == whole.rows)
    }

    // MARK: Introspection against a real DescribeTable/ListTables

    @Test func introspectorReportsRealKeySchemaAndIndexes() async throws {
        let table = "berry_conf_\(UUID().uuidString.prefix(8))"
        try await createTable(name: table, partitionKey: "Artist", sortKey: "SongTitle")
        defer { Task { await deleteTable(name: table) } }

        let connection = try await makeConnection()
        defer { Task { await connection.close() } }

        let objects = try await connection.introspector.objects(in: nil)
        #expect(objects.contains { $0.name == table && $0.kind == .table })

        let detail = try await connection.introspector.tableDetail(TableRef(name: table))
        #expect(detail.columns.map(\.name) == ["Artist", "SongTitle"])
        #expect(detail.columns.allSatisfy { $0.isPrimaryKey })

        let ddl = try await connection.introspector.ddl(of: SchemaObject(kind: .table, name: table))
        #expect(ddl.contains("PARTITION KEY"))
        #expect(ddl.contains("SORT KEY"))
    }

    // MARK: Transaction statements

    /// A write before a refused ROLLBACK stays, which is what the refusal
    /// tells the user.
    @Test func transactionStatementsAreRefusedAndUndoNothing() async throws {
        let table = "berry_conf_\(UUID().uuidString.prefix(8))"
        try await createTable(name: table, partitionKey: "Artist")
        defer { Task { await deleteTable(name: table) } }
        let connection = try await makeConnection()
        defer { Task { await connection.close() } }

        await #expect(throws: DriverError.self) { try await drain(connection.execute("BEGIN")) }
        _ = try await drain(connection.execute("INSERT INTO \"\(table)\" (\"Artist\") VALUES ('Acme Band')"))
        for sql in ["ROLLBACK", "COMMIT"] {
            await #expect(throws: DriverError.self) { try await drain(connection.execute(sql)) }
        }

        let rows = try await drain(connection.execute("SELECT * FROM \"\(table)\"")).rows
        #expect(rows == [[.text("Acme Band")]])
    }

    // MARK: ping/close

    @Test func pingAndCloseWork() async throws {
        let connection = try await makeConnection()
        #expect(await connection.ping())
        await connection.close()
        #expect(await connection.ping() == false)
    }

    // MARK: Native fallback parity
    //
    // dynamodb-local enforces no IAM, so the denial that triggers the fallback
    // can't be produced here. These tests run DynamoDBConnection.performNative
    // directly and compare each outcome with the PartiQL statement it replaces.

    private func makeClient() throws -> DynamoDBHTTPClient {
        try DynamoDBHTTPClient(config: makeConfig(), session: HTTPDriverSession(session: URLSession(configuration: .ephemeral)))
    }

    /// nil on success; otherwise the DynamoDB exception type (the text before ":").
    private func outcome(_ body: () async throws -> Void) async -> String? {
        do {
            try await body()
            return nil
        } catch DriverError.queryFailed(let message, _, _) {
            return String(message.prefix { $0 != ":" })
        } catch {
            return "\(error)"
        }
    }

    private func withMusicTable(
        _ body: (_ name: String, _ table: String, _ connection: DynamoDBConnection) async throws -> Void
    ) async throws {
        let table = "berry_conf_\(UUID().uuidString.prefix(8))"
        try await createTable(name: table, partitionKey: "Artist", sortKey: "SongTitle")
        defer { Task { await deleteTable(name: table) } }
        let connection = try await makeConnection()
        defer { Task { await connection.close() } }
        try await body(table, PartiQLDialect().quoteIdentifier(table), connection)
    }

    @Test func nativeInsertOfAnExistingKeyFailsLikePartiQLInsert() async throws {
        try await withMusicTable { name, table, connection in
            let insert = "INSERT INTO \(table) (\"Artist\", \"SongTitle\") VALUES ('Acme', 'Hit')"
            _ = try await drain(connection.execute(insert))
            let write = try #require(PartiQLNativeTranslation.write(insert))

            let partiQL = await outcome { _ = try await drain(connection.execute(insert)) }
            let native = await outcome { try await connection.performNative(write) }
            #expect(partiQL != nil)
            #expect(native == "ConditionalCheckFailedException")
        }
    }

    @Test func nativeUpdateOfAMissingItemFailsLikePartiQLUpdate() async throws {
        try await withMusicTable { name, table, connection in
            let update = "UPDATE \(table) SET \"Status\" = 'live' WHERE \"Artist\" = 'Ghost' AND \"SongTitle\" = 'None'"
            let write = try #require(PartiQLNativeTranslation.write(update))

            let partiQL = await outcome { _ = try await drain(connection.execute(update)) }
            let native = await outcome { try await connection.performNative(write) }
            #expect(partiQL != nil)
            #expect(native == "ConditionalCheckFailedException")
            // Neither path may have created the item (an UpdateItem upsert would).
            #expect(try await drain(connection.execute("SELECT * FROM \(table)")).rows.isEmpty)
        }
    }

    /// Several edited attributes of one item in one statement, one of them a
    /// reserved word, through either path.
    @Test func severalAttributesAreUpdatedInOneStatement() async throws {
        try await withMusicTable { name, table, connection in
            for artist in ["PartiQL", "Native"] {
                _ = try await drain(connection.execute(
                    "INSERT INTO \(table) VALUE {'Artist': '\(artist)', 'SongTitle': 'Hit', 'Awards': 1}"
                ))
                let clause = PartiQLDialect().setClause([("Status", .text("live")), ("Awards", .int(2))])
                let update = "UPDATE \(table) \(clause) WHERE \"Artist\" = '\(artist)' AND \"SongTitle\" = 'Hit'"
                if artist == "Native" {
                    try await connection.performNative(try #require(PartiQLNativeTranslation.write(update)))
                } else {
                    _ = try await drain(connection.execute(update))
                }
                let read = try await drain(connection.execute(
                    "SELECT * FROM \(table) WHERE \"Artist\" = '\(artist)' AND \"SongTitle\" = 'Hit'"
                ))
                let item = Dictionary(uniqueKeysWithValues: zip(read.columns.map(\.name), try #require(read.rows.first)))
                #expect(item["Status"] == .text("live"), "\(artist)")
                #expect(item["Awards"] == .int(2), "\(artist)")
            }
        }
    }

    @Test func nativeDeleteOfAMissingItemMatchesPartiQL() async throws {
        try await withMusicTable { name, table, connection in
            let delete = "DELETE FROM \(table) WHERE \"Artist\" = 'Ghost' AND \"SongTitle\" = 'None'"
            let write = try #require(PartiQLNativeTranslation.write(delete))

            let partiQL = await outcome { _ = try await drain(connection.execute(delete)) }
            let native = await outcome { try await connection.performNative(write) }
            #expect(
                (partiQL == nil) == (native == nil),
                "PartiQL: \(partiQL ?? "ok"), native: \(native ?? "ok") — see NativeWriteRequest.make(.delete)"
            )
        }
    }

    @Test func nativeWritesStoreTheSameAttributeValuesAsPartiQL() async throws {
        try await withMusicTable { name, table, connection in
            let dialect = PartiQLDialect()
            // "Status" is a DynamoDB reserved word.
            let values: [(column: String, value: BerryValue)] = [
                ("Text", .text("O'Brien, (live) = \"x\"")), ("Int", .int(42)), ("Negative", .int(-7)),
                ("Double", .double(1.5)), ("Decimal", .decimal("12345678901234567890.123456789")),
                ("Flag", .bool(true)), ("Nothing", .null), ("Status", .text("live")),
            ]
            func insert(_ artist: String) -> String {
                let names = (["Artist", "SongTitle"] + values.map { $0.column }).map(dialect.quoteIdentifier)
                let literals = ([BerryValue.text(artist), .text("Hit")] + values.map { $0.value }).map(dialect.literal)
                return "INSERT INTO \(table) (\(names.joined(separator: ", "))) VALUES (\(literals.joined(separator: ", ")))"
            }
            func update(_ artist: String, _ column: String, _ value: BerryValue) -> String {
                "UPDATE \(table) SET \(dialect.quoteIdentifier(column)) = \(dialect.literal(value))"
                    + " WHERE \"Artist\" = '\(artist)' AND \"SongTitle\" = 'Hit'"
            }

            _ = try await drain(connection.execute(insert("ViaPartiQL")))
            try await connection.performNative(try #require(PartiQLNativeTranslation.write(insert("ViaNative"))))
            for (column, value) in values {
                _ = try await drain(connection.execute(update("ViaPartiQL", column, value)))
                try await connection.performNative(
                    try #require(PartiQLNativeTranslation.write(update("ViaNative", column, value)))
                )
            }

            let items = try await makeClient().scan(table: name, limit: nil, after: nil).items
            var byArtist: [String: [String: Any]] = [:]
            for item in items {
                guard let artist = (item["Artist"] as? [String: Any])?["S"] as? String else { continue }
                var attributes = item
                attributes["Artist"] = nil
                byArtist[artist] = attributes
            }
            let viaPartiQL = try #require(byArtist["ViaPartiQL"])
            let viaNative = try #require(byArtist["ViaNative"])
            #expect(
                NSDictionary(dictionary: viaPartiQL).isEqual(to: viaNative),
                "PartiQL stored \(viaPartiQL)\nnative stored \(viaNative)"
            )
        }
    }

    @Test func exponentNumberLiteralBehavesTheSameOnBothPaths() async throws {
        try await withMusicTable { name, table, connection in
            let big = PartiQLDialect().literal(.double(1e20))   // "1e+20"
            func insert(_ artist: String) -> String {
                "INSERT INTO \(table) (\"Artist\", \"SongTitle\", \"Big\") VALUES ('\(artist)', 'Hit', \(big))"
            }
            let partiQL = await outcome { _ = try await drain(connection.execute(insert("ViaPartiQL"))) }
            let write = try #require(PartiQLNativeTranslation.write(insert("ViaNative")))
            let native = await outcome { try await connection.performNative(write) }
            #expect((partiQL == nil) == (native == nil), "PartiQL: \(partiQL ?? "ok"), native: \(native ?? "ok")")
        }
    }

    @Test func scanPaginatesThroughEveryItemLikePartiQLSelectStar() async throws {
        try await withMusicTable { name, table, connection in
            for artist in ["A", "B", "C"] {
                _ = try await drain(connection.execute(
                    "INSERT INTO \(table) (\"Artist\", \"SongTitle\") VALUES ('\(artist)', 'Hit')"
                ))
            }
            let client = try makeClient()
            var artists: [String] = []
            var page: DynamoDBHTTPClient.ScanPage?
            var pages = 0
            repeat {
                page = try await client.scan(table: name, limit: 1, after: page)
                pages += 1
                artists += (page?.items ?? []).compactMap { ($0["Artist"] as? [String: Any])?["S"] as? String }
            } while page?.lastEvaluatedKey != nil && pages < 10

            #expect(artists.sorted() == ["A", "B", "C"])
            #expect(pages >= 3)
            #expect(try await drain(connection.execute("SELECT * FROM \(table)")).rows.count == 3)
        }
    }
}
