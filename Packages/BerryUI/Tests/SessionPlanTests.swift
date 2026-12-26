import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// The plan of a running statement in the Processes view.
@MainActor
@Suite("Session plan", .timeLimit(.minutes(2)))
struct SessionPlanTests {
    nonisolated static let document = """
        [{"Plan": {"Node Type": "Aggregate", "Strategy": "Plain", "Startup Cost": 4100.2, "Total Cost": 4100.3, "Plan Rows": 1, "Plans": [
        {"Node Type": "Seq Scan", "Relation Name": "orders", "Schema": "public", "Alias": "orders", "Startup Cost": 0,
        "Total Cost": 4050, "Plan Rows": 20000, "Parent Relationship": "Outer", "Filter": "(orders.customer_id = $1)"}]}}]
        """

    static func plan(
        of target: SessionSnapshot, _ answer: Result<RunningPlan.Kind, any Error>, after wait: @escaping @MainActor () async -> Void = {}
    ) -> SessionPlan {
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .postgres, name: "Shop"),
            connection: RecordedConnection(matching: .contains), capabilities: Capabilities(explain: true, processList: true),
            dialect: PostgresDialect(), driverDisplayName: "PostgreSQL", tunnel: nil, recordHistory: false
        )
        return SessionPlan(of: target, result: PlanResult(statement: target.query, session: session), objects: [], driver: .postgres) {
            await wait()
            let raw = RawPlan(
                format: .postgresJSON, columns: [ColumnMeta(name: "QUERY PLAN", declaredType: "json")], rows: [[.json(document)]]
            )
            let kind = try answer.get()
            return RunningPlan(
                raw: raw, kind: kind, searchPath: kind == .inUse ? nil : "shop, public", takenAt: Date(timeIntervalSince1970: 1_766_400_000)
            )
        }
    }

    /// A model whose list has `sessions` and that opens plans with `answer`.
    static func model(
        _ sessions: [SessionSnapshot], _ answer: Result<RunningPlan.Kind, any Error> = .success(.inUse),
        after wait: @escaping @MainActor () async -> Void = {}
    ) async -> ProcessListModel {
        let model = ProcessListModel(
            activity: PostgresDialect().activity, driver: .postgres,
            load: { _ in ServerActivityListing(sessions: sessions, access: ActivityAccess(login: "alice"), connectionID: UUID()) },
            send: { _, _, _ in .sent }, openPlan: { target, _ in plan(of: target, answer, after: wait) }
        )
        model.appear()
        await model.waitForLoad()
        model.selection = sessions.first?.key
        return model
    }

    @Test func aPlanTakesThePlaceOfTheListUntilEscape() async throws {
        let running = ProcessListStateTests.session(4242, query: "SELECT count(*) FROM orders WHERE customer_id = $1")
        let model = await Self.model([running], .success(.estimate(withoutValues: true)))
        #expect(model.canShowPlan(of: running))
        model.showPlan(of: running)
        let plan = try #require(model.plan)
        await plan.waitUntilShown()
        guard case .plan? = plan.result.reading else {
            Issue.record("\(String(describing: plan.result.reading))")
            return
        }
        #expect(plan.buffer.rowCount == 1)
        #expect(plan.note.contains("without the actual values") && plan.note.contains("4242") && plan.note.contains("shop"))
        // A table of the same name in another schema would be another one.
        #expect(plan.note.contains("shop, public"))
        #expect(plan.result.kind == nil)

        #expect(!model.closes(onEscape: true))
        #expect(model.plan == nil)
        #expect(model.selection == running.key)
        #expect(model.closes(onEscape: true))
    }

    @Test func aPlanIsOfferedOnlyForARunningStatementThatHasOne() async throws {
        let change = ProcessListStateTests.session(1, query: "ALTER TABLE orders ADD note text")
        let idle = ProcessListStateTests.session(2, state: "idle", query: "SELECT 1")
        let running = ProcessListStateTests.session(3, query: "SELECT 1")
        let model = await Self.model([change, idle, running])
        #expect(!model.canShowPlan(of: change) && !model.canShowPlan(of: idle) && model.canShowPlan(of: running))
        // Nor for a list of the past.
        model.show(try #require(model.history.moments.first))
        await model.waitForPast()
        #expect(!model.canShowPlan(of: running))
        model.showPlan(of: running)
        #expect(model.plan == nil)
    }

    @Test(arguments: [
        RunningPlanError.finished, .cutOff, .noPlan, .lacksValues, .tooOld, .missingPrivilege("PROCESS"), .otherDatabase("shop"), .tookTooLong,
        .unknownName("relation \"orders\" does not exist", searchPath: "public"),
    ])
    func whyThereIsNoPlanIsSaid(error: RunningPlanError) async throws {
        let plan = Self.plan(of: ProcessListStateTests.session(4242), .failure(error))
        await plan.waitUntilShown()
        let message = SessionPlan.message(for: error)
        #expect(plan.buffer.failure?.message == message)
        switch error {
        case .missingPrivilege(let name), .otherDatabase(let name): #expect(message.contains(name))
        case .finished: #expect(message.contains("finished"))
        case .tooOld: #expect(message.contains("5.7") && message.contains("10.9"))
        case .unknownName(let words, let path): #expect(message.contains(words) && message.contains(path))
        default: break
        }
    }

    /// The session runs by it, so it is not one that was "not run".
    @Test func aPlanInUseSaysSoInItsHeader() async throws {
        let plan = Self.plan(of: ProcessListStateTests.session(4242), .success(.inUse))
        await plan.waitUntilShown()
        guard case .plan(let summary, let outline)? = plan.result.reading else { throw DriverError.notConnected }
        let kind = L("In use, with estimated numbers")
        #expect(plan.result.kind == kind)
        let text = plan.result.markdown(summary, outline)
        #expect(text.contains(kind) && !text.contains(outline.kind))
    }

    @Test func aStoppedPlanStaysStopped() async throws {
        let gate = AsyncStream<Void>.makeStream()
        let plan = Self.plan(of: ProcessListStateTests.session(4242), .success(.inUse)) { for await _ in gate.stream {} }
        #expect(plan.buffer.state == .running)
        plan.stop()
        gate.continuation.finish()
        await plan.waitUntilShown()
        #expect(plan.buffer.state == .cancelled)
        #expect(plan.result.reading == nil)
    }
}

@MainActor
@Suite("Session plan pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct SessionPlanPictures {
    private func write(_ name: String, _ answer: Result<RunningPlan.Kind, any Error>, width: CGFloat = 1000) async throws {
        let running = ProcessListStateTests.session(4242, query: "SELECT count(*) FROM orders WHERE customer_id = $1")
        let model = await SessionPlanTests.model([running], answer)
        model.showPlan(of: running)
        await model.plan?.waitUntilShown()
        try await ViewSnapshot.write(
            "processes-plan-\(name)", size: CGSize(width: width, height: 480), settle: .milliseconds(400),
            ProcessListView(model: model, onClose: {})
        )
    }

    @Test func pictures() async throws {
        try await write("in-use", .success(.inUse))
        try await write("estimate", .success(.estimate(withoutValues: true)))
        try await write("unknown-name", .failure(RunningPlanError.unknownName("relation \"orders\" does not exist", searchPath: "public")))
        try await write("estimate-narrow", .success(.estimate(withoutValues: true)), width: 320)
        try await write("finished", .failure(RunningPlanError.finished))
        try await write("cut-off", .failure(RunningPlanError.cutOff), width: 480)
        try await write("privilege", .failure(RunningPlanError.missingPrivilege("PROCESS")))
    }
}
