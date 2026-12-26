import BerryAI
import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import BerryLicense
import BerryStore
import Foundation
import Testing

@testable import BerryUI

/// A write the assistant proposes for a document store goes through the
/// write gate: its approval card shows what the gate asks, and the card's
/// answer is the gate's answer. The executor is wired to the controller the
/// way `bind` wires it.
@MainActor
@Suite("AI panel writes to a document store", .serialized)
struct AIPanelWriteTests {
    private final class Finished {
        var value = false
    }

    private func makeController(_ session: DataSourceSession) throws -> AIPanelController {
        let client = LicenseClient(baseURL: URL(string: "https://example.invalid")!)
        let controller = AIPanelController(
            license: LicenseManager(client: client), backendURL: URL(string: "https://example.invalid")!,
            store: try BerryStore(path: ":memory:")
        )
        controller.useOfflineAccount()
        controller.loadSettings = { _ in nil }
        controller.saveSettings = { _, _ in }
        controller.bind(session: nil, dataSourceSession: session, catalog: nil, objects: [], profileID: nil)
        return controller
    }

    private func makeExecutor(_ controller: AIPanelController) -> QueryToolExecutor {
        QueryToolExecutor(
            gate: ApprovalGateAdapter(controller: controller),
            options: .init(autoApproveSelects: true),
            onPropose: { _, _ in },
            executeStatement: { [weak controller] sql, lease, autoRun, card in
                await controller?.runDirectStatement(sql, lease: lease, autoRun: autoRun, card: card) ?? .denied
            },
            directStatementDanger: { [weak controller] sql in controller?.directStatementDanger(sql) ?? .safe }
        )
    }

    /// Starts `statement` as a `run_sql` call and returns once it shows a
    /// card or ends without one, waiting up to 150 seconds.
    private func start(
        _ statement: String, on executor: QueryToolExecutor, controller: AIPanelController
    ) async throws -> (call: Task<ToolOutcome, Never>, finished: Finished) {
        let finished = Finished()
        let call = Task { @MainActor in
            let outcome = await executor.execute(
                AIToolCall(id: UUID().uuidString, name: "run_sql", args: ["sql": statement])
            )
            finished.value = true
            return outcome
        }
        let deadline = ContinuousClock.now + .seconds(150)
        while controller.pendingApproval == nil, !finished.value, ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        return (call, finished)
    }

    /// The call's outcome once it ends. A second card is a failure, denied
    /// here so the call does not wait for the card's timeout.
    private func outcome(
        of started: (call: Task<ToolOutcome, Never>, finished: Finished), controller: AIPanelController
    ) async throws -> ToolOutcome {
        let deadline = ContinuousClock.now + .seconds(150)
        while !started.finished.value, ContinuousClock.now < deadline {
            if controller.pendingApproval != nil {
                Issue.record("a second card was shown")
                controller.resolveApproval(false)
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        return await started.call.value
    }

    @Test func productionNoSQLWriteRequiresGate() async throws {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let controller = try makeController(session)
        let statement = #"db.users.insertOne({name: "ann"})"#

        // Reaching the boundary is not enough: with no card behind it the
        // gate refuses, and that is what the model is told.
        let ungated = await controller.runDirectStatement(
            statement, lease: .alwaysValid(), autoRun: false, card: .noCard
        )
        guard case .failed(let message) = ungated else {
            Issue.record("expected the write to be refused, got \(ungated)")
            return
        }
        #expect(message == "Write was not approved")
        #expect(await connection.writes.isEmpty)

        let started = try await start(statement, on: makeExecutor(controller), controller: controller)
        let card = try #require(controller.pendingApproval)
        #expect(card.danger == .confirm(.writeOnProduction))
        #expect(card.expectedTypedName == nil)
        #expect(await connection.writes.isEmpty)

        controller.resolveApproval(true)

        #expect(try await outcome(of: started, controller: controller).status == "ok")
        #expect(await connection.writes.count == 1)
    }

    @Test func declinedCardDoesNotWrite() async throws {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let controller = try makeController(session)

        let started = try await start(
            #"db.users.insertOne({name: "ann"})"#, on: makeExecutor(controller), controller: controller
        )
        #expect(controller.pendingApproval != nil)
        controller.resolveApproval(false)

        #expect(try await outcome(of: started, controller: controller).status == "denied")
        #expect(await connection.writes.isEmpty)
    }

    /// A connection that never asks still has the assistant wait.
    @Test func aConnectionThatNeverAsksStillShowsTheCard() async throws {
        let connection = GateTestDataSourceConnection()
        let never = ConnectionProtection(confirmation: .never)
        let controller = try makeController(GateTestSessions.dataSource(connection, protection: never))

        let started = try await start(
            #"db.users.deleteOne({name: "ann"})"#, on: makeExecutor(controller), controller: controller
        )
        let card = try #require(controller.pendingApproval)
        #expect(card.danger == .confirm(.deleteData))
        #expect(await connection.writes.isEmpty)
        controller.resolveApproval(true)

        #expect(try await outcome(of: started, controller: controller).status == "ok")
        #expect(await connection.writes.count == 1)
    }

    /// The documents of one `insertMany` are approved together: one card,
    /// which on production asks for the connection's name.
    @Test func writeManyAsksOncePerBatch() async throws {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let controller = try makeController(session)

        let started = try await start(
            "db.users.insertMany([{n: 1}, {n: 2}, {n: 3}])", on: makeExecutor(controller), controller: controller
        )
        let card = try #require(controller.pendingApproval)
        #expect(card.danger == .typedConfirm(
            objectName: GateTestSessions.connectionName, reason: .batchOnProduction(count: 3)
        ))
        #expect(card.expectedTypedName == GateTestSessions.connectionName)

        controller.resolveApproval(true, typed: GateTestSessions.connectionName)

        #expect(try await outcome(of: started, controller: controller).status == "ok")
        #expect(await connection.writes.count == 3)
    }

    /// The gate compares the name typed into the card, so a card approved
    /// with another name writes nothing and the model reads why.
    @Test func cardApprovedWithAnotherNameDoesNotWrite() async throws {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let controller = try makeController(session)

        let started = try await start(
            "db.users.insertMany([{n: 1}, {n: 2}])", on: makeExecutor(controller), controller: controller
        )
        #expect(controller.pendingApproval != nil)
        controller.resolveApproval(true, typed: "orders")

        #expect(try await outcome(of: started, controller: controller) == .failed("Write was not approved"))
        #expect(await connection.writes.isEmpty)
    }

    /// Dropping a collection on production asks for the collection's name
    /// on the card.
    @Test func droppingACollectionOnProductionAsksForItsNameOnTheCard() async throws {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let controller = try makeController(session)

        let started = try await start("db.users.drop()", on: makeExecutor(controller), controller: controller)
        let card = try #require(controller.pendingApproval)
        #expect(card.danger == .typedConfirm(objectName: "users", reason: .dropOnProduction))

        controller.resolveApproval(true, typed: "users")

        #expect(try await outcome(of: started, controller: controller).status == "ok")
        #expect(await connection.commands == ["db.users.drop()"])
    }

    /// An aggregation that ends in `$out` is sent as a query but replaces a
    /// collection, so on production its card asks for the target's name and
    /// nothing is sent until the gate has it.
    @Test func aggregationThatWritesOnProductionAsksForTheTargetOnTheCard() async throws {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let controller = try makeController(session)
        let statement = #"db.users.aggregate([{$match: {}}, {$out: "copy"}])"#

        let refused = try await start(statement, on: makeExecutor(controller), controller: controller)
        let card = try #require(controller.pendingApproval)
        #expect(card.danger == .typedConfirm(objectName: "copy", reason: .dropOnProduction))
        controller.resolveApproval(true, typed: "users")
        #expect(try await outcome(of: refused, controller: controller) == .failed("Write was not approved"))
        #expect(connection.queries == 0)

        let approved = try await start(statement, on: makeExecutor(controller), controller: controller)
        #expect(controller.pendingApproval != nil)
        controller.resolveApproval(true, typed: "copy")
        #expect(try await outcome(of: approved, controller: controller).status == "ok")
        #expect(connection.queries == 1)
    }

    /// A read on production runs with no card and no prompt.
    @Test func readOnProductionShowsNoCard() async throws {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let controller = try makeController(session)

        #expect(controller.directStatementDanger("db.users.find({})") == .safe)
        let started = try await start("db.users.find({})", on: makeExecutor(controller), controller: controller)

        #expect(controller.pendingApproval == nil)
        #expect(try await outcome(of: started, controller: controller).status == "ok")
        #expect(connection.queries == 1)
        #expect(await connection.writes.isEmpty)
    }

    /// Off production an insert needs no confirmation from the gate; the
    /// card, which every write of the assistant gets, is the only one.
    @Test func insertOffProductionRunsOnTheCardAlone() async throws {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: false)
        let controller = try makeController(session)

        let started = try await start(
            #"db.users.insertOne({name: "ann"})"#, on: makeExecutor(controller), controller: controller
        )
        let card = try #require(controller.pendingApproval)
        #expect(card.danger == .safe)

        controller.resolveApproval(true)

        #expect(try await outcome(of: started, controller: controller).status == "ok")
        #expect(await connection.writes.count == 1)
    }
}
