@testable import BerryCore
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryUI

/// A tab on a scripted connection.
@MainActor
struct DynamoDBTabFixture {
    /// Answers every question the same way and keeps what was asked.
    final class Prompter: WritePrompter, @unchecked Sendable {
        private let approves: Bool
        private let lock = NSLock()
        private var asked: [String] = []

        init(approves: Bool) { self.approves = approves }

        var texts: [String] { lock.withLock { asked } }

        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            lock.withLock { asked += prompt.operations.map(\.display) }
            return approves ? .approved(typed: prompt.expectedTypedName) : .declined
        }
    }

    let connection: ScriptedItemConnection
    let session: Session
    let state: DynamoDBQueryTabState
    let prompter: Prompter

    init(
        _ answers: [Result<DynamoDBItemResponse, any Error>] = [], detailsFailures: [any Error] = [],
        waitsAtEnd: Bool = false, approves: Bool = true,
        protection: ConnectionProtection = ConnectionProtection(isProduction: true)
    ) {
        let connection = ScriptedItemConnection(
            details: DynamoDBReadFormTests.details, detailsFailures: detailsFailures, answers: answers, waitsAtEnd: waitsAtEnd
        )
        let prompter = Prompter(approves: approves)
        self.connection = connection
        self.prompter = prompter
        session = Session(
            id: UUID(), profileID: UUID(), protection: protection,
            config: ConnectionConfig(driver: .dynamodb, name: "Shop", database: "eu-west-1"), connection: connection,
            capabilities: Capabilities(), dialect: SQLiteDialect(), driverDisplayName: "DynamoDB", tunnel: nil,
            recordHistory: false
        )
        state = DynamoDBQueryTabState(table: "orders", presenter: { prompter })
    }

    func requests() async -> [DynamoDBItemRequest] { await connection.requests }

    /// Loads the keys and runs a Query of one customer.
    func query() async {
        await state.loadDetails(of: "orders", on: session)
        state.form.partitionText = "c1"
        state.run(on: session)
        await state.waitUntilFinished()
    }

    nonisolated static func item(_ placed: Int, _ more: DynamoDBItem = [:]) -> DynamoDBItem {
        var item: DynamoDBItem = ["customer": .string("c1"), "placed": .number("\(placed)")]
        for (name, value) in more { item[name] = value }
        return item
    }

    nonisolated static func page(
        _ items: [DynamoDBItem], next: DynamoDBItem? = nil, units: Double = 0.5, read: Int
    ) -> Result<DynamoDBItemResponse, any Error> {
        .success(DynamoDBItemResponse(items: items, lastEvaluatedKey: next, capacityUnits: units, count: items.count, scannedCount: read))
    }

    nonisolated static func refusal(_ code: String) -> Result<DynamoDBItemResponse, any Error> {
        var fields = ServerErrorFields()
        fields.code = code
        return .failure(DriverError.queryFailed(message: "\(code): refused", code: 400, fields: fields))
    }
}

@MainActor
@Suite("DynamoDB query tab")
struct DynamoDBQueryTabTests {
    private typealias Fixture = DynamoDBTabFixture

    @Test func oneRunIsOnePageAndTheNextOneIsAskedFor() async throws {
        let fixture = Fixture([
            Fixture.page([Fixture.item(1), Fixture.item(2, ["b": .bool(true)])], next: Fixture.item(2), read: 100),
            Fixture.page([Fixture.item(3, ["a": .stringSet(["x"])])], units: 1, read: 40),
        ])
        await fixture.query()
        let state = fixture.state
        #expect(await fixture.requests().count == 1)
        #expect(state.totals == .init(items: 2, read: 100, units: 0.5))
        #expect(state.buffer.columns.map(\.name) == ["customer", "placed", "b"])
        #expect(state.canLoadMore)

        // What is typed by now is another request.
        state.form.partitionText = "c2"
        state.loadMore(on: fixture.session)
        await state.waitUntilFinished()
        let requests = await fixture.requests()
        #expect(requests.count == 2)
        let next = try #require(requests.first).resumed(at: Fixture.item(2))
        #expect(requests.last == next)
        #expect(state.totals == .init(items: 3, read: 140, units: 1.5))
        #expect(state.buffer.columns.map(\.name) == ["customer", "placed", "b", "a"])
        #expect(state.buffer.rows.allSatisfy { $0.count == 4 })
        #expect(state.buffer.rows.last == [.text("c1"), .int(3), .null, .json(#"{"SS":["x"]}"#)])
        #expect(!state.canLoadMore)
    }

    @Test func aPageThatFailsKeepsTheRowsAndItsPlace() async {
        let fixture = Fixture([
            Fixture.page([Fixture.item(1)], next: Fixture.item(1), read: 1),
            Fixture.refusal("ProvisionedThroughputExceededException"),
        ])
        await fixture.query()
        fixture.state.loadMore(on: fixture.session)
        await fixture.state.waitUntilFinished()
        #expect(fixture.state.pageError == "refused")
        #expect(fixture.state.failure == nil)
        #expect(fixture.state.items.count == 1)
        #expect(fixture.state.canLoadMore)
    }

    @Test func aScanWaitsForTheWord() async throws {
        let fixture = Fixture()
        fixture.state.form.isScan = true
        fixture.state.run(on: fixture.session)
        #expect(fixture.state.pendingScan != nil)
        #expect(!fixture.state.isRunning)
        fixture.state.dismissScan()
        fixture.state.startScan(on: fixture.session)
        #expect(!fixture.state.isRunning)

        fixture.state.mode = .json
        fixture.state.json = #"{"Operation": "Scan", "TableName": "other"}"#
        fixture.state.run(on: fixture.session)
        #expect(fixture.state.pendingScan?.table == "other")
        #expect(await fixture.requests().isEmpty)
        fixture.state.startScan(on: fixture.session)
        await fixture.state.waitUntilFinished()
        let sent = await fixture.requests()
        #expect(sent.map(\.table) == ["other"])
        #expect(sent.first?.limit == nil, "nothing is added to what was typed")
    }

    /// The notice was about another request than the one that is typed now.
    @Test func aScanThatWaitsIsDroppedWhenTheFormChanges() async {
        let fixture = Fixture()
        let state = fixture.state
        let changes: [@MainActor (DynamoDBQueryTabState) -> Void] = [
            { $0.form.limit = 10 }, { $0.form.limitText = "20" }, { $0.form.filters[0].text = "c" },
            { $0.form.filters = [] }, { $0.form.isConsistent = true }, { $0.form.isScan = false },
        ]
        for change in changes {
            var filter = DynamoDBReadForm.FilterRow()
            filter.attribute = "a"
            filter.text = "b"
            state.form.filters = [filter]
            state.form.isScan = true
            state.run(on: fixture.session)
            #expect(state.pendingScan != nil)
            let same = state.form
            state.form = same
            #expect(state.pendingScan != nil, "nothing changed")
            change(state)
            #expect(state.pendingScan == nil)
            state.startScan(on: fixture.session)
            #expect(!state.isRunning)
        }
        #expect(await fixture.requests().isEmpty)
    }

    @Test func aScanThatWaitsIsDroppedWhenTheJSONChanges() async {
        let fixture = Fixture()
        let state = fixture.state
        state.mode = .json
        state.json = #"{"Operation": "Scan", "TableName": "other"}"#
        state.run(on: fixture.session)
        #expect(state.pendingScan != nil)
        state.json = #"{"Operation": "Scan", "TableName": "another"}"#
        #expect(state.pendingScan == nil)
        state.startScan(on: fixture.session)
        #expect(!state.isRunning)
        #expect(state.hasUnsentText, "it was not sent, so closing the tab asks")
        #expect(await fixture.requests().isEmpty)
    }

    @Test func stopEndsAReadAndItsTabCanRunAgain() async throws {
        let fixture = Fixture(waitsAtEnd: true)
        await fixture.state.loadDetails(of: "orders", on: fixture.session)
        fixture.state.form.partitionText = "c1"
        fixture.state.run(on: fixture.session)
        #expect(fixture.state.isRunning)
        for _ in 0..<30_000 {
            if await !fixture.requests().isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await fixture.requests().count == 1)
        fixture.state.cancel()
        await fixture.state.waitUntilFinished()
        #expect(fixture.state.outcome == .stopped)
        #expect(fixture.state.failure == nil)
        #expect(!fixture.state.isRunning)
    }

    @Test func aWriteTypedAsJSONIsAskedAboutAsItIsSent() async throws {
        let text = #"{"Operation": "DeleteItem", "TableName": "orders", "Key": {"customer": {"S": "c1"}, "placed": {"N": "1"}}}"#
        let request = try DynamoDBItemRequest(text: text)
        for approves in [false, true] {
            let fixture = Fixture(approves: approves)
            fixture.state.mode = .json
            fixture.state.json = text
            fixture.state.run(on: fixture.session)
            await fixture.state.waitUntilFinished()
            #expect(fixture.prompter.texts == [request.text])
            #expect(await fixture.requests() == (approves ? [request] : []))
            #expect(fixture.state.outcome == (approves ? .written(.deleteItem) : .notApproved))
            #expect(fixture.state.hasUnsentText == !approves, "the history has only what was sent")
            #expect(!fixture.state.canOpenItems)
        }
        let readOnly = Fixture(protection: ConnectionProtection(isReadOnly: true))
        readOnly.state.mode = .json
        readOnly.state.json = text
        readOnly.state.run(on: readOnly.session)
        await readOnly.state.waitUntilFinished()
        #expect(readOnly.prompter.texts.isEmpty)
        #expect(await readOnly.requests().isEmpty)
    }

    @Test func theModesCarryOverWhatIsTyped() async throws {
        let fixture = Fixture()
        let state = fixture.state
        await state.loadDetails(of: "orders", on: fixture.session)
        state.choose(.json)
        let start = try DynamoDBItemRequest(text: state.json)
        #expect(start.body["KeyConditionExpression"] as? String == "#pk = :pk")
        #expect(start.body["ExpressionAttributeNames"] as? [String: String] == ["#pk": "customer"])
        #expect(state.json.contains(#""S": """#), "the type of the key is given, its value is not")
        #expect(!state.hasUnsentText)
        state.choose(.form)
        #expect(state.mode == .form)

        state.form.partitionText = "c1"
        let form = state.form
        state.choose(.json)
        #expect(try DynamoDBItemRequest(text: state.json) == form.request(details: DynamoDBReadFormTests.details))
        state.choose(.form)
        #expect(state.form == form)

        state.choose(.json)
        state.json = #"{"Operation": "GetItem", "TableName": "orders", "Key": {"customer": {"S": "c1"}}}"#
        #expect(state.hasUnsentText)
        state.choose(.form)
        #expect(state.mode == .json)
        #expect(state.staysJSON)
        state.run(on: fixture.session)
        await state.waitUntilFinished()
        #expect(!state.hasUnsentText, "the history has it")
    }

    @Test func aRequestThatCannotBeSentSaysWhy() async {
        let fixture = Fixture()
        fixture.state.run(on: fixture.session)
        #expect(fixture.state.problem == .keysUnknown)
        fixture.state.mode = .json
        fixture.state.json = #"{"TableName": "orders"}"#
        fixture.state.run(on: fixture.session)
        #expect(fixture.state.problem == .request(.noOperation))
        #expect(!fixture.state.isRunning)
        #expect(await fixture.requests().isEmpty)
    }

    @Test func keysThatCouldNotBeReadAreReadAgain() async {
        let fixture = Fixture(detailsFailures: [DriverError.connectionFailed("slow")])
        let state = fixture.state
        await state.loadDetails(of: "orders", on: fixture.session)
        #expect(state.tableWithoutKeys == "orders")
        #expect(!state.canAddItems)
        state.run(on: fixture.session)
        #expect(state.problem == .keysUnknown)

        await state.loadDetails(of: "orders", on: fixture.session)
        #expect(state.tableWithoutKeys == nil)
        #expect(state.problem == nil)
        #expect(state.canAddItems)
    }

    @Test func aPageWithoutAMatchIsNotTheEnd() async {
        let fixture = Fixture([
            Fixture.page([], next: Fixture.item(1), read: 100), Fixture.page([], read: 40),
        ])
        await fixture.query()
        #expect(fixture.state.hasOnlyMisses)
        fixture.state.loadMore(on: fixture.session)
        await fixture.state.waitUntilFinished()
        #expect(!fixture.state.hasOnlyMisses, "all was read")
    }

    /// Stop comes while the question about the write is open.
    @Test func aWriteThatWasStoppedBeforeItWasSentSaysSo() async {
        let fixture = Fixture()
        let state = fixture.state
        state.mode = .json
        state.json = #"{"Operation": "DeleteItem", "TableName": "orders", "Key": {"customer": {"S": "c1"}}}"#
        state.run(on: fixture.session)
        state.cancel()
        await state.waitUntilFinished()
        #expect(state.outcome == .notSent)
        #expect(state.hasUnsentText)
        #expect(await fixture.requests().isEmpty)
    }

    @Test func anotherIndexHasOtherKeys() {
        let state = Fixture().state
        state.form.partitionText = "c1"
        state.form.sortComparison = .equal
        state.chooseIndex("by_status")
        #expect(state.form.partitionText.isEmpty)
        #expect(state.form.sortComparison == nil)
        state.form.limit = 7
        state.chooseTable("customers")
        #expect(state.form.index == nil)
        #expect(state.form.limit == 7)
    }

    // MARK: - Workspace

    @Test func aRequestInTheHistoryOpensInATabThatCanSendIt() throws {
        let store = TemporaryStoreFile()
        defer { store.remove() }
        let workspace = try WorkspaceViewModel(storePath: store.path)
        workspace.session = Fixture().session
        #expect(workspace.hasItemAPI)
        let text = #"{"Operation": "Query", "TableName": "orders"}"#
        workspace.openQueryFromHistory(text)
        guard case .dynamoDBQuery(let state)? = workspace.activeTab else {
            Issue.record("\(String(describing: workspace.activeTab?.id))")
            return
        }
        #expect(state.json == text)
        #expect(!workspace.hasUnsavedChanges(.dynamoDBQuery(state)))
        state.json += " "
        #expect(workspace.hasUnsavedChanges(.dynamoDBQuery(state)))

        workspace.openQueryFromHistory(#"SELECT * FROM "orders""#)
        guard case .editor? = workspace.activeTab else {
            Issue.record("PartiQL opened in another tab than the editor")
            return
        }
    }

    // MARK: - Texts

    @Test func theCostIsSaidBeforeAScan() throws {
        let english = try bundle("en")
        let scan = try DynamoDBRead(table: "orders", limit: 100).request()
        let notes = DynamoDBQueryText.scanNotes(scan, size: DynamoDBReadFormTests.details.size, bundle: english)
        #expect(notes.count == 3)
        #expect(notes[1].contains("orders has about \(1_200_000.formatted()) items"))
        #expect(notes[1].contains("about 500 read capacity units"))
        #expect(notes[2].contains("up to 128 units"))
        #expect(DynamoDBQueryText.mostUnits(limit: nil, isConsistent: true) == 256)
        #expect(DynamoDBQueryText.mostUnits(limit: 1, isConsistent: true) == 100)
        #expect(DynamoDBQueryText.mostUnits(limit: 2, isConsistent: false) == 100)
        #expect(DynamoDBQueryText.units(forReading: 1, isConsistent: false) == 1)
        #expect(DynamoDBQueryText.units(forReading: .max, isConsistent: true) == 1 << 51)
    }

    @Test func everyComposedTextIsTranslated() throws {
        let english = try bundle("en")
        let vietnamese = try bundle("vi")
        let scan = try DynamoDBRead(table: "orders").request()
        let size = DynamoDBReadFormTests.details.size
        let texts: [(Bundle) -> [String]] = [
            { DynamoDBQueryText.scanNotes(scan, size: size, bundle: $0) },
            { [DynamoDBQueryText.totals(.init(items: 3, read: 4, units: 1), bundle: $0)] },
            { bundle in
                let outcomes: [DynamoDBQueryTabState.Outcome] = [
                    .stopped, .notSent, .notApproved, .written(.deleteItem), .written(.putItem), .written(.updateItem),
                ]
                return outcomes.map { DynamoDBQueryText.outcome($0, bundle: bundle) }
            },
            { bundle in
                let problems: [DynamoDBReadForm.Problem] = [
                    .noTable, .keysUnknown, .noKeyValue("a"), .noAttribute, .notOfType(attribute: "a", .number), .noIndex("a"),
                    .limit, .request(.noOperation), .request(.unknownOperation("X")), .request(.noTable),
                    .request(.emptySet(attribute: "a")), .request(.notJSON("x")),
                ]
                return problems.map { DynamoDBQueryText.problem($0, bundle: bundle) }
            },
            { bundle in
                let problems: [DynamoDBItemEditor.Problem] = [
                    .change(.keyChanged("a")), .change(.noKey("a")), .change(.keyType("a", expected: .string)),
                    .change(.tooManyAttributes(200)), .unchanged, .gone, .conflict, .keyTaken,
                ]
                return problems.map { DynamoDBQueryText.problem($0, bundle: bundle) }
            },
        ]
        for text in texts {
            for (one, other) in zip(text(english), text(vietnamese)) { #expect(one != other) }
        }
    }

    private func bundle(_ language: String) throws -> Bundle {
        let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
        return try #require(Bundle(path: path))
    }
}

@MainActor
@Suite("DynamoDB item editor")
struct DynamoDBItemEditorTests {
    private typealias Fixture = DynamoDBTabFixture

    /// A tab with one row that is open in the editor.
    private func opened(
        _ item: DynamoDBItem, then answers: [Result<DynamoDBItemResponse, any Error>], approves: Bool = true
    ) async throws -> (Fixture, DynamoDBItemEditor) {
        let fixture = Fixture([Fixture.page([item], read: 1)] + answers, approves: approves)
        await fixture.query()
        fixture.state.openItem(at: 0)
        return (fixture, try #require(fixture.state.editor))
    }

    @Test func aSaveChangesOnlyWhatWasEditedAndComparesItFirst() async throws {
        let long = "12345678901234567890123456789012345678"
        let stored = Fixture.item(1, ["note": .string("old"), "status": .string("open"), "exact": .number(long)])
        // The row has a part of the item, as one from an index can.
        let (fixture, editor) = try await opened(
            Fixture.item(1, ["note": .string("older")]), then: [Fixture.page([stored], read: 1), Fixture.page([], read: 0)]
        )
        await editor.reread(on: fixture.session)
        #expect(try DynamoDBJSON.item(text: editor.text) == stored)
        #expect(!editor.isDirty)
        editor.text = editor.text.replacingOccurrences(of: "\"old\"", with: "\"new\"")
        let change = try #require(await editor.save(on: fixture.session))

        let sent = try #require(await fixture.requests().last)
        #expect(sent.operation == .updateItem)
        #expect(Set((sent.body["ExpressionAttributeNames"] as? [String: String] ?? [:]).values) == ["customer", "note"])
        #expect((sent.body["ConditionExpression"] as? String)?.contains("=") == true)
        #expect(fixture.prompter.texts == [sent.text])

        await fixture.state.finishEditing(editor, change)
        #expect(fixture.state.editor == nil)
        #expect(fixture.state.items.first?["note"] == .string("new"))
        #expect(fixture.state.items.first?["exact"] == .number(long))
        #expect(fixture.state.buffer.rows.first?.count == fixture.state.buffer.columns.count)
        #expect(fixture.state.outcome == .written(.updateItem))
    }

    @Test func aConflictWritesNothingAndIsNotSentAgain() async throws {
        let (fixture, editor) = try await opened(
            Fixture.item(1, ["note": .string("old")]), then: [Fixture.refusal("ConditionalCheckFailedException")]
        )
        editor.text = editor.text.replacingOccurrences(of: "\"old\"", with: "\"new\"")
        #expect(await editor.save(on: fixture.session) == nil)
        #expect(editor.problem == .conflict)
        #expect(editor.isDirty)
        #expect(await fixture.requests().count == 2)
    }

    /// The row can come from an index that holds only the keys, and a
    /// deletion compared with those would take whatever else is there.
    @Test func anItemThatWasNotReadWholeIsNotDeleted() async throws {
        let row = Fixture.item(1)
        let stored = Fixture.item(1, ["note": .string("old")])
        let (fixture, editor) = try await opened(row, then: [
            Fixture.refusal("AccessDeniedException"), Fixture.page([], read: 0), Fixture.page([stored], read: 1),
        ])
        #expect(await editor.delete(on: fixture.session) == nil)
        for problem in [DynamoDBItemEditor.Problem.server("refused"), .gone] {
            await editor.reread(on: fixture.session)
            #expect(editor.problem == problem)
            #expect(!editor.isReading && !editor.isWhole)
            #expect(await editor.delete(on: fixture.session) == nil)
        }
        #expect(await fixture.requests().allSatisfy { !$0.operation.writes })

        await editor.reread(on: fixture.session)
        #expect(editor.isWhole)
        #expect(await editor.delete(on: fixture.session) == .deleted)
        let sent = try #require(await fixture.requests().last)
        #expect(Set((sent.body["ExpressionAttributeNames"] as? [String: String] ?? [:]).values) == ["customer", "note"])
    }

    /// A save compares what it changes, also with a row that lacks it.
    @Test func anItemThatWasNotReadWholeIsSavedUnderACondition() async throws {
        let (fixture, editor) = try await opened(Fixture.item(1), then: [Fixture.refusal("AccessDeniedException")])
        await editor.reread(on: fixture.session)
        editor.text = DynamoDBJSON.text(of: Fixture.item(1, ["note": .string("new")]))
        #expect(await editor.save(on: fixture.session) != nil)
        let sent = try #require(await fixture.requests().last)
        #expect((sent.body["ConditionExpression"] as? String)?.contains("attribute_not_exists") == true)
    }

    @Test func aDeletedItemLeavesItsRow() async throws {
        let item = Fixture.item(1, ["note": .string("old")])
        let (fixture, editor) = try await opened(item, then: [Fixture.page([item], read: 1)])
        await editor.reread(on: fixture.session)
        let change = try #require(await editor.delete(on: fixture.session))
        #expect(change == .deleted)
        let sent = try #require(await fixture.requests().last)
        #expect(sent.operation == .deleteItem)
        #expect(sent.body["ConditionExpression"] != nil)
        await fixture.state.finishEditing(editor, change)
        #expect(fixture.state.items.isEmpty)
        #expect(fixture.state.buffer.rows.isEmpty)
    }

    @Test func aNewItemNeverReplacesOne() async throws {
        let fixture = Fixture([Fixture.refusal("ConditionalCheckFailedException")])
        await fixture.state.loadDetails(of: "orders", on: fixture.session)
        fixture.state.newItem()
        let editor = try #require(fixture.state.editor)
        #expect(editor.isNew)
        editor.text = DynamoDBJSON.text(of: Fixture.item(9, ["empty": .string("")]))
        #expect(await editor.save(on: fixture.session) == nil)
        #expect(editor.problem == .keyTaken)
        let sent = try #require(await fixture.requests().last)
        #expect(sent.operation == .putItem)
        #expect(sent.onlyAdds)
    }

    @Test func whatIsNotApprovedOrNotReadableIsNotSent() async throws {
        let (fixture, editor) = try await opened(Fixture.item(1, ["note": .string("old")]), then: [], approves: false)
        #expect(await editor.save(on: fixture.session) == nil)
        #expect(editor.problem == .unchanged)
        let text = editor.text
        editor.text = "{"
        _ = await editor.save(on: fixture.session)
        guard case .text(.notJSON)? = editor.problem else {
            Issue.record("\(String(describing: editor.problem))")
            return
        }
        editor.text = text.replacingOccurrences(of: "\"old\"", with: "\"new\"")
        #expect(await editor.save(on: fixture.session) == nil)
        #expect(editor.problem == .notApproved)
        editor.text = text.replacingOccurrences(of: "\"c1\"", with: "\"c2\"")
        _ = await editor.save(on: fixture.session)
        #expect(editor.problem == .change(.keyChanged("customer")))
        #expect(await fixture.requests().count == 1)
    }

    @Test func theSizeIsWorkedOut() async throws {
        let (_, editor) = try await opened(Fixture.item(1), then: [])
        await editor.measure()
        #expect(editor.size == Fixture.item(1).approximateBytes)
        editor.text = "{"
        #expect(editor.size == nil)
    }
}
