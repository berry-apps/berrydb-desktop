import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import Foundation
import Testing

@testable import BerryUI

/// Writes to a document, vector or search connection are approved by the
/// same gate as SQL statements, and reach the connection only with an
/// approval that covers them.
@Suite("Data source write gate")
struct DataSourceWriteGateTests {
    private let insertAnn = DataSourceChangeSet.insert(collection: "users", document: .object([("name", .string("ann"))]))

    private func commands(_ changes: [DataSourceChangeSet]) -> [String] {
        changes.map { DataSourceCommandPreview.render($0, kind: .document) }
    }

    private func numbered(_ index: Int) -> DataSourceChangeSet {
        .insert(collection: "users", document: .object([("n", .int(Int64(index)))]))
    }

    @Test func insertOnProductionAsksOnceAndRunsWhenApproved() async {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let prompter = GateTestPrompter(.approve)

        let batch = await DataSourceWriteGate.apply([insertAnn], on: session, presenter: prompter)

        #expect(batch == DataSourceBatchOutcome(succeeded: 1, affected: 1, outcome: .succeeded))
        #expect(prompter.levels == [.confirm(.writeOnProduction)])
        #expect(prompter.prompts.first?.operations.map(\.display) == [
            DataSourceCommandPreview.render(insertAnn, kind: .document),
        ])
        #expect(await connection.commands == commands([insertAnn]))
    }

    @Test func theCountOfChangedDocumentsStopsAtTheLargestNumber() async {
        let session = GateTestSessions.dataSource(GateTestDataSourceConnection(affectedCount: .max), isProduction: false)

        let batch = await DataSourceWriteGate.apply([numbered(1), numbered(2)], on: session, presenter: nil)

        #expect(batch == DataSourceBatchOutcome(succeeded: 2, affected: .max, outcome: .succeeded))
    }

    @Test func declinedInsertOnProductionDoesNotReachTheConnection() async {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let prompter = GateTestPrompter(.decline)

        let batch = await DataSourceWriteGate.apply([insertAnn], on: session, presenter: prompter)

        #expect(batch == DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled))
        #expect(prompter.prompts.count == 1)
        #expect(await connection.writes.isEmpty)
    }

    /// With no prompter installed nobody can confirm, so production refuses.
    @Test func productionRefusesWhenNothingCanAsk() async {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)

        let batch = await DataSourceWriteGate.apply([insertAnn], on: session, presenter: nil)

        #expect(batch.outcome == .cancelled)
        #expect(await connection.writes.isEmpty)
    }

    @Test func insertOffProductionRunsWithoutAPrompt() async {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: false)
        let prompter = GateTestPrompter(.decline)

        let batch = await DataSourceWriteGate.apply([insertAnn], on: session, presenter: prompter)

        #expect(batch.outcome == .succeeded)
        #expect(prompter.prompts.isEmpty)
        #expect(await connection.commands == commands([insertAnn]))
    }

    /// Several writes approved together cost one dialog, which on
    /// production asks for the connection's name.
    @Test func batchOnProductionAsksOnceForTheConnectionName() async {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let prompter = GateTestPrompter(.approve)
        let changes = [numbered(1), numbered(2), numbered(3)]

        let batch = await DataSourceWriteGate.apply(changes, on: session, presenter: prompter)

        #expect(batch == DataSourceBatchOutcome(succeeded: 3, affected: 3, outcome: .succeeded))
        #expect(prompter.levels == [
            .typedConfirm(objectName: GateTestSessions.connectionName, reason: .batchOnProduction(count: 3)),
        ])
        #expect(await connection.commands == commands(changes))
    }

    @Test func batchOnProductionWithAWrongNameTypedWritesNothing() async {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let prompter = GateTestPrompter(.type("orders"))

        let batch = await DataSourceWriteGate.apply([numbered(1), numbered(2)], on: session, presenter: prompter)

        #expect(batch.outcome == .cancelled)
        #expect(await connection.writes.isEmpty)
    }

    /// Three rows chosen for deletion, one of them without an id: nothing is
    /// deleted, nobody is asked, and the reason is given.
    @Test(arguments: [BerryDocument.null, .string(""), .object([])])
    func aDeleteWithoutAnIDRefusesTheBatch(_ empty: BerryDocument) async {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let prompter = GateTestPrompter(.approve)
        let changes = [BerryDocument.int(1), empty, .int(3)].map { DataSourceChangeSet.delete(collection: "users", id: $0) }

        let batch = await DataSourceWriteGate.apply(changes, on: session, presenter: prompter)

        #expect(batch.outcome == .failed(DataSourceError.deleteWithoutID.localizedDescription))
        #expect(prompter.prompts.isEmpty)
        #expect(await connection.writes.isEmpty)
    }

    /// Both forms of the delete of one document, by its id and by a filter
    /// that is exact, are asked about and refused alike.
    @Test func bothDeletesOfOneDocumentPassTheSameGate() async {
        let forms = [false, true].map { hasOwnCollation in
            DocumentEdit.deletion(of: .string("ann"), in: "users", kind: .document, hasOwnCollation: hasOwnCollation)
        }
        #expect(commands(forms)[0] != commands(forms)[1])
        for change in forms {
            let production = GateTestDataSourceConnection()
            let prompter = GateTestPrompter(.decline)
            let asked = await DataSourceWriteGate.apply(
                [change], on: GateTestSessions.dataSource(production, isProduction: true), presenter: prompter
            )
            #expect(asked.outcome == .cancelled)
            #expect(prompter.levels == [.confirm(.writeOnProduction)])
            #expect(await production.writes.isEmpty)

            let readOnly = GateTestDataSourceConnection()
            let session = GateTestSessions.dataSource(
                readOnly, protection: ConnectionProtection(confirmation: .never, isReadOnly: true)
            )
            let refused = await DataSourceWriteGate.apply([change], on: session, presenter: GateTestPrompter(.approve))
            #expect(refused.succeeded == 0)
            #expect(refused.outcome != .succeeded)
            #expect(await readOnly.writes.isEmpty)
        }
    }

    @Test func droppingACollectionOnProductionAsksForItsName() async {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let prompter = GateTestPrompter(.approve)
        let drop = DataSourceChangeSet.dropCollection(collection: "users")

        let batch = await DataSourceWriteGate.apply([drop], on: session, presenter: prompter)

        #expect(batch.outcome == .succeeded)
        #expect(prompter.levels == [.typedConfirm(objectName: "users", reason: .dropOnProduction)])
        #expect(await connection.commands == commands([drop]))
    }

    /// A batch stops at the first failure and says how far it got.
    @Test func batchStopsAtTheFirstFailure() async {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: false)
        let rejected = DataSourceChangeSet.insert(collection: "users", document: .object([("reject", .bool(true))]))

        let batch = await DataSourceWriteGate.apply([numbered(1), rejected, numbered(2)], on: session, presenter: nil)

        #expect(batch == DataSourceBatchOutcome(succeeded: 1, affected: 1, outcome: .failed("rejected by the server")))
        #expect(await connection.commands == commands([numbered(1)]))
    }

    /// An approval covers the writes it was given for and no others, each
    /// as many times as it was approved.
    @Test func approvalCoversOnlyTheWritesItWasGivenFor() async throws {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let authorization = try #require(
            await DataSourceWriteGate.authorize([numbered(1)], on: session, presenter: GateTestPrompter(.approve))
        )

        await #expect(throws: WriteNotApprovedError.self) {
            try await DataSourceWriteGate.write(numbered(2), on: session, authorization: authorization)
        }
        try await DataSourceWriteGate.write(numbered(1), on: session, authorization: authorization)
        await #expect(throws: WriteNotApprovedError.self) {
            try await DataSourceWriteGate.write(numbered(1), on: session, authorization: authorization)
        }
        #expect(await connection.commands == commands([numbered(1)]))
    }

    /// An approval given on one connection is not valid on another.
    @Test func approvalDoesNotCarryToAnotherSession() async throws {
        let connection = GateTestDataSourceConnection()
        let approved = GateTestSessions.dataSource(GateTestDataSourceConnection(), isProduction: false)
        let other = GateTestSessions.dataSource(connection, isProduction: true)
        let authorization = try #require(await DataSourceWriteGate.authorize([insertAnn], on: approved, presenter: nil))

        await #expect(throws: WriteNotApprovedError.self) {
            try await DataSourceWriteGate.write(insertAnn, on: other, authorization: authorization)
        }
        #expect(await connection.writes.isEmpty)
    }

    /// An aggregation that writes is sent as a query, and is approved like
    /// a write before it is sent.
    @Test func aggregationThatWritesOnProductionAsksFirst() async throws {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let pipeline: [BerryDocument] = [.object([("$match", .object([]))]), .object([("$out", .string("copy"))])]
        let query = DataSourceQuery.mongoAggregate(collection: "users", pipeline: pipeline)

        let declined = GateTestPrompter(.decline)
        #expect(await DataSourceWriteGate.stream(query, on: session, presenter: declined) == nil)
        #expect(declined.levels == [.typedConfirm(objectName: "copy", reason: .dropOnProduction)])
        #expect(declined.prompts.first?.operations.map(\.display) == [
            DataSourceCommandPreview.renderAggregate(collection: "users", pipeline: pipeline),
        ])
        #expect(await DataSourceWriteGate.stream(query, on: session, presenter: nil) == nil)
        #expect(connection.queries == 0)

        let stream = try #require(await DataSourceWriteGate.stream(query, on: session, presenter: GateTestPrompter(.approve)))
        for try await _ in stream {}
        #expect(connection.queries == 1)
    }

    /// A read is sent without asking, on production too.
    @Test func readOnProductionAsksNothing() async throws {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let prompter = GateTestPrompter(.decline)
        let read = DataSourceQuery.mongoAggregate(collection: "users", pipeline: [.object([("$match", .object([]))])])

        let stream = try #require(await DataSourceWriteGate.stream(read, on: session, presenter: prompter))
        for try await _ in stream {}

        #expect(prompter.prompts.isEmpty)
        #expect(connection.queries == 1)
    }

    @Test func creatingACollectionOnProductionAsksFirst() async {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let declined = GateTestPrompter(.decline)

        let refusal = await DataSourceWriteGate.applyCreateCollection(
            CollectionRef(name: "events"), options: .object([]), on: session, presenter: declined
        )

        #expect(refusal == WriteNotApprovedError().localizedDescription)
        #expect(declined.levels == [.confirm(.writeOnProduction)])
        #expect(declined.prompts.first?.operations.map(\.display) == [#"db.createCollection("events")"#])
        #expect(await connection.createdCollections.isEmpty)

        let error = await DataSourceWriteGate.applyCreateCollection(
            CollectionRef(name: "events"), options: .object([]), on: session, presenter: GateTestPrompter(.approve)
        )
        #expect(error == nil)
        #expect(await connection.createdCollections == ["events"])
    }
}
