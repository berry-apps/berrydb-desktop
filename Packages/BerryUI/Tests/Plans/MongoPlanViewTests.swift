import BerryAI
import BerryDataSourceKit
import BerryDriverKit
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

private struct NoCollections: DataSourceIntrospector {
    func collections() async throws -> [CollectionRef] { [] }
    func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { [:] }
}

/// Answers `explain` as it is told to and records what it was asked.
private actor ExplainingConnection: QueryExplaining {
    nonisolated let id = UUID()
    private nonisolated let answer: @Sendable () async throws -> String
    private(set) var asked: [(query: DataSourceQuery, limit: Duration?)] = []

    init(_ answer: @escaping @Sendable () async throws -> String) { self.answer = answer }

    nonisolated func explain(_ query: DataSourceQuery, measuring limit: Duration?) async throws -> String {
        await record(query, limit)
        return try await answer()
    }

    private func record(_ query: DataSourceQuery, _ limit: Duration?) { asked.append((query, limit)) }

    func listCollections() async throws -> [CollectionRef] { [] }
    func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {}
    nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: DataSourceError.unsupported("the statement ran")) }
    }
    func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult { DataSourceWriteResult(affectedCount: 0) }
    nonisolated func cancelCurrentQuery() {}
    nonisolated var introspector: any DataSourceIntrospector { NoCollections() }
    func ping() async -> Bool { true }
    func close() async {}
}

@MainActor
@Suite("Plans in the MongoDB shell", .serialized)
struct MongoPlanViewTests {
    private func makeSession(_ connection: ExplainingConnection, isReadOnly: Bool = false) -> DataSourceSession {
        DataSourceSession(
            profileID: nil, protection: ConnectionProtection(isReadOnly: isReadOnly), connection: connection, kind: .document,
            capabilities: DataSourceCapabilities(write: true), driverDisplayName: "MongoDB", displayName: "Shop"
        )
    }

    private func makeState(_ text: String, cursorAfter part: String? = nil) -> MongoShellTabState {
        let state = MongoShellTabState(title: "Untitled")
        state.text = text
        if let part, let range = text.range(of: part) {
            state.cursorLocation = text.utf16.distance(from: text.startIndex, to: range.upperBound)
        }
        return state
    }

    /// Nil when the plan did not fail.
    private func failureMessage(of state: MongoShellTabState) -> String? {
        guard case .failed(let message)? = state.results.first?.plan?.buffer.state else { return nil }
        return message
    }

    private func document(_ name: String, in server: String = "mongo9") throws -> String {
        try PlanPicture.document(name, in: server)
    }

    @Test func explainsTheStatementAtTheCursorAndRunsNothing() async throws {
        let answer = try document("index estimated")
        let connection = ExplainingConnection { answer }
        let state = makeState("db.a.find({ s: \";\" });\n db.b.find({ n: 5 });\ndb.c.find({})", cursorAfter: "n: 5")
        state.explain(on: makeSession(connection))
        await state.waitUntilFinished()
        let asked = await connection.asked
        #expect(asked.count == 1 && asked.first?.limit == nil)
        guard case .mongoFind("b", _, _, _)? = asked.first?.query else {
            Issue.record("another statement was explained")
            return
        }
        let plan = try #require(state.results.first?.plan)
        guard case .plan(let summary, let outline)? = plan.result.reading else {
            Issue.record("no plan was read")
            return
        }
        #expect(PlanSummaryText(summary, engine: "MongoDB").headline == "Finds documents of orders by index n_1.")
        #expect(outline.items.map(\.text.native) == ["FETCH", "IXSCAN"])
        #expect(!outline.countsExamined && plan.result.canBeMeasured)
        #expect(plan.buffer.originalPlan.fileExtension == "json")
    }

    @Test func aMeasurementShowsWhatWasExamined() async throws {
        let answer = try document("scan measured")
        let connection = ExplainingConnection { answer }
        let state = makeState("db.orders.find({ n: 5 })")
        state.explain(on: makeSession(connection), measuring: .seconds(60))
        await state.waitUntilFinished()
        #expect(await connection.asked.first?.limit == .seconds(60))
        guard case .plan(let summary, let outline)? = state.results.first?.plan?.result.reading else {
            Issue.record("no plan was read")
            return
        }
        #expect(outline.isMeasured && outline.countsExamined)
        let all = PlanNumberText.count(100_000)
        #expect(PlanSummaryText(summary, engine: "MongoDB").notes.last?.hasPrefix("Examined \(all) documents") == true)
        #expect(outline.items[0].copiedLines[0].contains("nReturned=10 docsExamined=\(all)"))
    }

    @Test(arguments: ["$out", "$merge"]) func anAggregationThatWritesIsNotOfferedToBeMeasured(stage: String) async {
        let connection = ExplainingConnection { "" }
        let session = makeSession(connection)
        let state = makeState("db.a.aggregate([{ \(stage): \"b\" }])")
        #expect(state.measureRefusal(on: session) == .writes)
        #expect(makeState("db.a.aggregate([{ $match: {} }])").measureRefusal(on: session) == nil)
        // Asked for all the same, it is not sent.
        state.explain(on: session, measuring: .seconds(60))
        await state.waitUntilFinished()
        #expect(await connection.asked.isEmpty)
        #expect(failureMessage(of: state)?.contains("$out or $merge") == true)
        // Its plan alone writes nothing.
        state.explain(on: session)
        await state.waitUntilFinished()
        #expect(await connection.asked.count == 1)
        #expect(state.results.first?.plan?.result.canBeMeasured == false)
    }

    @Test func onAReadOnlyConnectionAnUnknownStageIsNotMeasured() {
        let text = "db.a.aggregate([{ $newStage: {} }])"
        let connection = ExplainingConnection { "" }
        #expect(makeState(text).measureRefusal(on: makeSession(connection, isReadOnly: true)) == .mayWrite)
        #expect(makeState(text).measureRefusal(on: makeSession(connection)) == nil)
    }

    @Test(arguments: ["db.a.deleteOne({ n: 1 })", "db.a.getIndexes()", "no statement of the shell", "// a note"])
    func whatHasNoPlanIsNotSent(text: String) async {
        let connection = ExplainingConnection { "" }
        let state = makeState(text)
        state.explain(on: makeSession(connection))
        await state.waitUntilFinished()
        #expect(await connection.asked.isEmpty)
        let message = failureMessage(of: state)
        #expect(message != nil && message?.contains("couldn’t be completed") == false)
    }

    @Test func theMessageOfTheServerIsShown() async {
        let refusal = "not authorized on shop to execute command"
        let state = makeState("db.a.find({})")
        state.explain(on: makeSession(ExplainingConnection { throw DataSourceError.queryFailed(refusal) }))
        await state.waitUntilFinished()
        #expect(failureMessage(of: state)?.contains(refusal) == true)
    }

    /// The plan can repeat a value of the statement, so the assistant is told
    /// only that it was asked for.
    @Test func theAssistantIsNotGivenThePlan() async throws {
        let state = makeState("db.a.find({})")
        let answer = try document("index estimated")
        state.explain(on: makeSession(ExplainingConnection { answer }))
        await state.waitUntilFinished()
        let reader = TabReader(names: ["a"], language: .script, access: TabAccess(givesRows: true, keepsOwnText: true))
        let said = TabFacts(state, reader).part(limit: 200_000).text
        #expect(said.contains("The plan is not given.") && !said.contains("IXSCAN"), "\(said)")
    }

    @Test func theTimeLimitIsNamed() async {
        let state = makeState("db.a.find({})")
        state.explain(on: makeSession(ExplainingConnection { throw ExplainEnded.timeLimit(.seconds(60)) }), measuring: .seconds(60))
        await state.waitUntilFinished()
        guard case .notMeasured(let notice)? = state.results.first?.plan?.result.reading else {
            Issue.record("no notice")
            return
        }
        #expect(notice.isAtLimit && notice.detail != nil)
        #expect(state.hasText)
        state.text = " \n"
        #expect(!state.hasText)
    }

    @Test func stopEndsWaiting() async {
        let connection = ExplainingConnection {
            try await Task.sleep(for: .seconds(3_600))
            return ""
        }
        let state = makeState("db.a.find({})")
        state.explain(on: makeSession(connection), measuring: .seconds(600))
        state.cancel()
        await state.waitUntilFinished()
        #expect(!state.isRunning && state.results.first?.plan?.buffer.state == .cancelled)
    }

    // MARK: Pictures

    @Test(.enabled(if: ViewSnapshot.folder != nil), arguments: [
        "mongo9/scan estimated", "mongo9/scan measured", "mongo9/pipeline measured", "mongo9sharded/sharded sorted measured",
    ], [1_100, 420]) func pictures(plan: String, width: Int) async throws {
        let parts = plan.components(separatedBy: "/")
        let answer = try document(parts[1], in: parts[0])
        let state = makeState("db.orders.find({ n: 5 })")
        let session = makeSession(ExplainingConnection { answer })
        state.explain(on: session)
        await state.waitUntilFinished()
        try await ViewSnapshot.write(
            "mongo-\(parts[1].replacingOccurrences(of: " ", with: "-"))-\(width)", size: CGSize(width: width, height: 640),
            MongoShellTabView(
                state: state, session: session, collections: [],
                onApplyWrites: { _ in DataSourceBatchOutcome(succeeded: 0, outcome: .succeeded) }
            )
        )
    }
}
