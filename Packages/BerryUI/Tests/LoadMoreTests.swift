import BerryDriverDynamoDB
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// A table tab and an editor result on a connection whose reads stop at the
/// row limit offer the rows after it.
@MainActor
@Suite("Load more rows after the row limit")
struct LoadMoreTests {
    private static let detail = TableDetail(
        ref: TableRef(name: "T"),
        columns: [ColumnInfo(name: "n", declaredType: "N", isNullable: false, defaultValue: nil, isPrimaryKey: true)],
        indexes: [], foreignKeys: []
    )

    private func connection(
        findsNothingAtFirst: Bool = false, hold: (@Sendable (PagedConnection.Call) async -> Void)? = nil
    ) -> PagedConnection {
        PagedConnection(
            columns: ["n"], rows: (0..<2500).map { [.int(Int64($0))] }, capacityPerRead: 8, detail: Self.detail,
            findsNothingAtFirst: findsNothingAtFirst, hold: hold
        )
    }

    private func session(on connection: any DriverConnection) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: .dynamodb, name: "paged"),
            connection: connection, capabilities: Capabilities(), dialect: PartiQLDialect(),
            driverDisplayName: "Paged", tunnel: nil, recordHistory: false
        )
    }

    private func openTable(on session: Session) async -> TableTabState {
        let state = TableTabState(object: SchemaObject(kind: .table, name: "T"))
        state.load(session: session, catalog: SchemaCatalog(session: session))
        await state.buffer.waitUntilFinished()
        while !state.detailLoaded { await Task.yield() }
        return state
    }

    @Test func tableTabLoadsTheRowsAfterTheRowLimit() async {
        let connection = connection()
        let session = session(on: connection)
        let state = await openTable(on: session)
        #expect(state.buffer.rowCount == 1000)
        #expect(state.canLoadMore)

        state.loadMore(session: session)
        await state.buffer.waitUntilFinished()
        #expect(state.buffer.rows.map { $0[0] } == (0..<2000).map { .int(Int64($0)) })
        #expect(state.buffer.stats?.consumedCapacity == 16)

        state.loadMore(session: session)
        await state.buffer.waitUntilFinished()
        #expect(state.buffer.rowCount == 2500)
        #expect(!state.canLoadMore)
        #expect(connection.calls.count == 3)
    }

    /// The filter field can hold text that was never submitted. The position
    /// belongs to the statement that ran.
    @Test func tableTabContinuesTheFilterThatRan() async throws {
        let connection = connection()
        let session = session(on: connection)
        let state = await openTable(on: session)
        state.filterClause = #""n" > 0"#
        state.reload(session: session)
        await state.buffer.waitUntilFinished()
        state.filterClause = #""other" = 1"#
        state.loadMore(session: session)
        await state.buffer.waitUntilFinished()

        let ran = #"SELECT * FROM "T" WHERE "n" > 0 "#
        #expect(connection.calls.suffix(2) == [
            .page(ran, rowBudget: 1000, offset: 0), .page(ran, rowBudget: 1000, offset: 1000),
        ])
    }

    /// New rows sit below the loaded ones, so loading more would move them
    /// while an edit still names them by row number.
    @Test func pendingRowsHoldBackLoadingMore() async {
        let connection = connection()
        let session = session(on: connection)
        let state = await openTable(on: session)
        state.addInsertRow()
        #expect(!state.canLoadMore)
        state.loadMore(session: session)
        #expect(connection.calls.count == 1)
        state.discard()
        #expect(state.canLoadMore)

        state.stageEdit(row: 0, column: 0, text: "7")
        #expect(state.pendingCount == 1)
        #expect(!state.canLoadMore)
    }

    /// A table that turns out empty opens with a blank row to type into. A
    /// read that stopped before its end does not show the table is empty, and
    /// the blank row would hold back loading more.
    @Test func readThatFoundNothingYetOpensWithoutABlankRow() async {
        let session = session(on: connection(findsNothingAtFirst: true))
        let state = await openTable(on: session)
        #expect(state.buffer.rowCount == 0)
        #expect(state.buffer.columns.map(\.name) == ["n"])
        #expect(state.insertedRows.isEmpty)
        #expect(state.canLoadMore)
        state.loadMore(session: session)
        await state.buffer.waitUntilFinished()
        #expect(state.buffer.rowCount == 1000)
    }

    @Test func rowsAreNotAddedWhileMoreRowsLoad() async {
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        let connection = connection(hold: { call in
            if case .page(_, _, offset: 1000) = call { for await _ in released { break } }
        })
        let session = session(on: connection)
        let state = await openTable(on: session)
        state.loadMore(session: session)
        state.addInsertRow()
        state.pasteRows("1\n2")
        #expect(state.insertedRows.isEmpty)
        release.yield()
        await state.buffer.waitUntilFinished()
        #expect(state.buffer.rowCount == 2000)
        state.addInsertRow()
        #expect(state.insertedRows.count == 1)
    }

    /// Edits staged on a row that arrived later address it by its own key.
    @Test func loadedRowsCanBeEdited() async {
        let session = session(on: connection())
        let state = await openTable(on: session)
        state.loadMore(session: session)
        await state.buffer.waitUntilFinished()
        state.stageDeleteRows([1500])
        #expect(state.previewStatements(session: session) == [#"DELETE FROM "T" WHERE "n" = 1500"#])
    }

    @Test func editorResultLoadsTheRowsAfterItsRowLimit() async throws {
        let connection = connection()
        let session = session(on: connection)
        let document = EditorDocument(title: "Query", text: #"SELECT * FROM "T""#)
        document.autoLimit = 100
        await withCheckedContinuation { done in
            document.run(.all, on: session, onCompleted: { done.resume() })
        }
        let result = try #require(document.results.first)
        #expect(result.buffer.rowCount == 100)
        #expect(result.canLoadMore)

        result.loadMore(on: session)
        await result.buffer.waitUntilFinished()
        #expect(result.buffer.rows.map { $0[0] } == (0..<1100).map { .int(Int64($0)) })
    }

    /// A stopped statement ends the run: the statements after it may depend
    /// on rows it never read.
    @Test func stoppingAStatementEndsTheRun() async {
        let (reached, reach) = AsyncStream.makeStream(of: Void.self)
        let connection = connection(hold: { call in
            guard case .page(let sql, _, _) = call, sql.contains("first") else { return }
            reach.yield()
            // Ends when the read is stopped, which cancels this task.
            try? await Task.sleep(for: .seconds(600))
        })
        let session = session(on: connection)
        let document = EditorDocument(title: "Query", text: #"SELECT * FROM "first"; SELECT * FROM "second""#)
        await withCheckedContinuation { done in
            document.run(.all, on: session, onCompleted: { done.resume() })
            Task {
                for await _ in reached { break }
                document.cancel()
            }
        }
        #expect(document.results.count == 1)
        #expect(document.results.first?.buffer.state == .cancelled)
        #expect(connection.calls.count == 1)
    }

    @Test func editorWithoutARowLimitReadsEverything() async throws {
        let connection = connection()
        let document = EditorDocument(title: "Query", text: #"SELECT * FROM "T""#)
        document.autoLimit = nil
        await withCheckedContinuation { done in
            document.run(.all, on: session(on: connection), onCompleted: { done.resume() })
        }
        let result = try #require(document.results.first)
        #expect(result.buffer.rowCount == 2500)
        #expect(!result.canLoadMore)
        #expect(connection.calls == [.execute(#"SELECT * FROM "T""#)])
    }

    @Test func readCapacityIsShownInHalfUnits() {
        #expect(BufferStatusBar.format(readCapacity: 0.5) == L("\(0.5.formatted()) RCU"))
        #expect(BufferStatusBar.format(readCapacity: 128) == L("\("128") RCU"))
    }

    /// Both languages name the button, its explanation and the capacity.
    @Test(arguments: ["en", "vi"])
    func loadMoreStringsAreTranslated(language: String) throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/\(language).lproj/Localizable.strings")
        let strings = try #require(NSDictionary(contentsOf: file) as? [String: String])
        for key in ["Load %lld more", "%@ RCU", "Read capacity units consumed", "Consumed capacity"] {
            #expect(strings[key] != nil, "\(key)")
        }
    }
}

/// The same on dynamodb-local with a table of 5,000 items, opened through
/// the driver the app uses. Skipped without `BERRYDB_TEST_DYNAMODB`
/// (Tests/docker/compose.yml).
@MainActor
@Suite("Load more rows from DynamoDB", .enabled(if: DynamoDBTestServer.dynamodb != nil))
struct DynamoDBLoadMoreLiveTests {
    private static let itemCount = 5000

    @Test func rowLimitHoldsInATableTabAndTheEditorButNotInAnExport() async throws {
        let server = try #require(DynamoDBTestServer.dynamodb)
        let table = "berry_load_more_\(UUID().uuidString.prefix(8))"
        try await Self.createTable(table, itemCount: Self.itemCount, on: server)
        defer { Task { try? await Self.call("DeleteTable", ["TableName": table], on: server) } }

        let config = ConnectionConfig(
            driver: .dynamodb, name: "test", host: server.host, port: server.port, tlsMode: .disable,
            awsAccessKeyID: "fakeAccessKeyId", awsSecretAccessKey: "fakeSecretAccessKey", awsRegion: "us-east-1"
        )
        let connection = try await DynamoDBDriver().connect(config)
        defer { Task { await connection.close() } }
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: config, connection: connection,
            capabilities: DynamoDBDriver.capabilities, dialect: DynamoDBDriver.dialect,
            driverDisplayName: DynamoDBDriver.displayName, tunnel: nil, recordHistory: false
        )

        let tab = TableTabState(object: SchemaObject(kind: .table, name: table))
        tab.reload(session: session)
        await tab.buffer.waitUntilFinished()
        #expect(tab.buffer.state == .complete)
        #expect(tab.buffer.rowCount == 1000)
        #expect(tab.canLoadMore)
        tab.loadMore(session: session)
        await tab.buffer.waitUntilFinished()
        #expect(tab.buffer.rowCount == 2000)
        #expect(Set(tab.buffer.rows.map { "\($0)" }).count == 2000)

        let select = "SELECT * FROM \"\(table)\""
        let document = EditorDocument(title: "Query", text: select)
        await withCheckedContinuation { done in
            document.run(.all, on: session, onCompleted: { done.resume() })
        }
        let result = try #require(document.results.first)
        #expect(result.buffer.rowCount == 1000)
        #expect(result.canLoadMore)

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(table).csv")
        defer { try? FileManager.default.removeItem(at: file) }
        let exported = try await ExportEngine.export(
            stream: QueryService.execute(select, on: session, autoLimit: nil), to: file, format: .csv()
        )
        #expect(exported == Self.itemCount)
    }

    /// The second new row repeats a key, which DynamoDB refuses after it has
    /// saved an update, a delete and the first row. The tab then shows what
    /// the table holds and keeps only the two rows that are not in it.
    @Test func aRefusedEditLeavesTheTabWithWhatTheTableHolds() async throws {
        let server = try #require(DynamoDBTestServer.dynamodb)
        let table = "berry_partial_\(UUID().uuidString.prefix(8))"
        try await Self.createTable(table, itemCount: 5, on: server)
        defer { Task { try? await Self.call("DeleteTable", ["TableName": table], on: server) } }
        let config = ConnectionConfig(
            driver: .dynamodb, name: "test", host: server.host, port: server.port, tlsMode: .disable,
            awsAccessKeyID: "fakeAccessKeyId", awsSecretAccessKey: "fakeSecretAccessKey", awsRegion: "us-east-1"
        )
        let connection = try await DynamoDBDriver().connect(config)
        defer { Task { await connection.close() } }
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: config, connection: connection,
            capabilities: DynamoDBDriver.capabilities, dialect: DynamoDBDriver.dialect,
            driverDisplayName: DynamoDBDriver.displayName, tunnel: nil, recordHistory: false
        )
        for id in 0..<5 {
            for try await _ in connection.execute("UPDATE \"\(table)\" SET \"name\" = 'old' WHERE \"id\" = 'item-\(id)'") {}
        }

        let tab = TableTabState(object: SchemaObject(kind: .table, name: table))
        tab.load(session: session, catalog: SchemaCatalog(session: session))
        await tab.buffer.waitUntilFinished()
        while !tab.detailLoaded { try await Task.sleep(for: .milliseconds(10)) }
        #expect(tab.buffer.columns.map(\.name) == ["id", "name"])
        func row(_ id: String) throws -> Int { try #require(tab.buffer.rows.firstIndex { $0[0] == .text(id) }) }
        tab.stageEdit(row: try row("item-1"), column: 1, text: "new")
        tab.stageDeleteRows([try row("item-2")])
        tab.pasteRows("fresh\tfirst\nitem-3\trepeated\nlater\tlast")
        #expect(tab.pendingCount == 5)

        await tab.save(on: session)

        let stored = Dictionary(uniqueKeysWithValues: tab.buffer.rows.map { ($0[0], $0[1]) })
        #expect(stored == [
            .text("item-0"): .text("old"), .text("item-1"): .text("new"), .text("item-3"): .text("old"),
            .text("item-4"): .text("old"), .text("fresh"): .text("first"),
        ])
        #expect(tab.insertedRows == [[.value(.text("item-3")), .value(.text("repeated"))], [.value(.text("later")), .value(.text("last"))]])
        #expect(tab.pendingCount == 2)
        let message = try #require(tab.applyError)
        #expect(message.contains("Duplicate primary key"))
        #expect(message.contains("'later'"))

        // Without the refused row the rest is saved, and nothing twice.
        tab.stageDeleteRows([tab.buffer.rowCount])
        await tab.save(on: session)
        #expect(tab.applyError == nil)
        #expect(tab.pendingCount == 0)
        #expect(tab.buffer.rowCount == 6)

        // The last save can be taken back, but not over a later change.
        let before = Set(tab.buffer.rows)
        tab.stageEdit(row: try row("item-1"), column: 1, text: "newer")
        tab.stageNull(row: try row("item-0"), column: 1)
        tab.stageEdit(row: try row("item-3"), column: 1, text: "mine")
        tab.stageDeleteRows([try row("item-4")])
        tab.pasteRows("added\trow")
        await tab.save(on: session)
        #expect(tab.applyError == nil)
        for try await _ in connection.execute("UPDATE \"\(table)\" SET \"name\" = 'theirs' WHERE \"id\" = 'item-3'") {}
        await tab.openUndo(session: session)?.value
        let review = try #require(tab.staging.review)
        // What was added or deleted cannot be compared with what was saved,
        // so only the two edits are taken back.
        #expect(review.leftOut.map(\.name) == ["id = item-3", "id = item-4", "id = added"])
        #expect(review.statements.count == 2)
        await tab.staging.commitReview()
        #expect(tab.applyError == nil)
        let left: Set<BerryValue> = [.text("item-3"), .text("item-4"), .text("added")]
        #expect(Set(tab.buffer.rows.filter { !left.contains($0[0]) }) == before.filter { !left.contains($0[0]) })
        #expect(Set(tab.buffer.rows.map { $0[0] }).intersection(left) == [.text("item-3"), .text("added")])
    }

    /// DynamoDB converts no string to a number and refuses one for a number
    /// key, so what is pasted, typed or imported has to be a number already.
    /// `n` is no key: its type is the one of the values read.
    @Test func aNumberKeyTakesPastedTypedAndImportedDigits() async throws {
        let server = try #require(DynamoDBTestServer.dynamodb)
        let table = "berry_number_\(UUID().uuidString.prefix(8))"
        try await Self.createTable(table, itemCount: 0, keyType: "N", on: server)
        defer { Task { try? await Self.call("DeleteTable", ["TableName": table], on: server) } }
        let config = ConnectionConfig(
            driver: .dynamodb, name: "test", host: server.host, port: server.port, tlsMode: .disable,
            awsAccessKeyID: "fakeAccessKeyId", awsSecretAccessKey: "fakeSecretAccessKey", awsRegion: "us-east-1"
        )
        let connection = try await DynamoDBDriver().connect(config)
        defer { Task { await connection.close() } }
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: config, connection: connection,
            capabilities: DynamoDBDriver.capabilities, dialect: DynamoDBDriver.dialect,
            driverDisplayName: DynamoDBDriver.displayName, tunnel: nil, recordHistory: false
        )
        for try await _ in connection.execute("INSERT INTO \"\(table)\" VALUE {'id': 1, 'n': 5, 's': 'x'}") {}

        let tab = TableTabState(object: SchemaObject(kind: .table, name: table))
        tab.load(session: session, catalog: SchemaCatalog(session: session))
        await tab.buffer.waitUntilFinished()
        while !tab.detailLoaded { try await Task.sleep(for: .milliseconds(10)) }
        func column(_ name: String) throws -> Int { try #require(tab.buffer.columns.firstIndex { $0.name == name }) }
        var pasted = ["", "", ""]
        for (name, text) in [("id", "2"), ("n", "1.50"), ("s", "007")] { pasted[try column(name)] = text }
        tab.pasteRows(pasted.joined(separator: "\t"))
        tab.addInsertRow()
        for (name, text) in [("id", "3"), ("n", "7"), ("s", "00123")] {
            tab.stageEdit(row: tab.buffer.rowCount + 1, column: try column(name), text: text)
        }
        await tab.save(on: session)
        #expect(tab.applyError == nil)

        let result = try await CSVImporter.import(
            records: [CSVParser.Record(line: 2, fields: ["4"])], into: TableRef(name: table),
            mapping: [.init(csvIndex: 0, tableColumn: "id", catalogType: "Number (N)")], on: session
        )
        #expect(result == CSVImporter.Result(insertedRows: 1, failure: nil))

        for condition in [
            "\"id\" = 2 AND \"n\" = 1.5 AND \"s\" = '007'", "\"id\" = 3 AND \"n\" = 7 AND \"s\" = '00123'", "\"id\" = 4",
        ] {
            var count = 0
            for try await event in connection.execute("SELECT * FROM \"\(table)\" WHERE \(condition)") {
                if case .rows(let rows) = event { count += rows.count }
            }
            #expect(count == 1, "\(condition)")
        }
    }

    private static func createTable(
        _ name: String, itemCount: Int, keyType: String = "S", on server: DynamoDBTestServer
    ) async throws {
        try await call("CreateTable", [
            "TableName": name, "BillingMode": "PAY_PER_REQUEST",
            "KeySchema": [["AttributeName": "id", "KeyType": "HASH"]],
            "AttributeDefinitions": [["AttributeName": "id", "AttributeType": keyType]],
        ], on: server)
        // BatchWriteItem takes at most 25 items:
        // https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_BatchWriteItem.html
        for start in stride(from: 0, to: itemCount, by: 25) {
            let puts = (start..<min(start + 25, itemCount)).map { ["PutRequest": ["Item": ["id": ["S": "item-\($0)"]]]] }
            try await call("BatchWriteItem", ["RequestItems": [name: puts]], on: server)
        }
    }

    /// dynamodb-local 3.3.2 reads the access key from the Authorization
    /// header and does not check the signature, so a fixture request needs no
    /// signer.
    private static func call(_ target: String, _ body: [String: Any], on server: DynamoDBTestServer) async throws {
        var request = URLRequest(url: try #require(URL(string: "http://\(server.host):\(server.port)/")))
        request.httpMethod = "POST"
        request.setValue("application/x-amz-json-1.0", forHTTPHeaderField: "Content-Type")
        request.setValue("DynamoDB_20120810.\(target)", forHTTPHeaderField: "X-Amz-Target")
        request.setValue(
            "AWS4-HMAC-SHA256 Credential=fakeAccessKeyId/20260101/us-east-1/dynamodb/aws4_request, "
                + "SignedHeaders=host;x-amz-date, Signature=0",
            forHTTPHeaderField: "Authorization"
        )
        request.setValue("20260101T000000Z", forHTTPHeaderField: "X-Amz-Date")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        try #require(
            (response as? HTTPURLResponse)?.statusCode == 200, "\(target): \(String(decoding: data, as: UTF8.self))"
        )
    }
}
