import BerryDataSourceKit
import BerryDriverKit
import Foundation
import Testing

@testable import BerryDriverMongo

@Suite("MongoDB explain")
struct MongoExplainTests {
    private let find = DataSourceQuery.mongoFind(
        collection: "orders", filter: .object([("n", .int(5))]), projection: nil, limit: 3
    )

    private func explain(_ transport: MongoStubTransport) -> MongoExplain {
        MongoExplain(database: "shop") {
            let config = ConnectionConfig(driver: .mongodb, name: "test", host: "stub-host", port: 27017)
            let client = try MongoWireClient(config: config, transport: transport)
            try await client.connect()
            return client
        }
    }

    private func requests(_ transport: MongoStubTransport) -> [BerryDocument] {
        transport.sentCommands.filter { $0["explain"] != nil }
    }

    @Test func withoutALimitTheServerOnlyPlans() async throws {
        let transport = MongoStubTransport(handlers: [helloHandler, { _ in okReply([("queryPlanner", .object([]))]) }])
        _ = try await explain(transport).run(find, measuring: nil)
        let request = try #require(requests(transport).first)
        #expect(request["verbosity"] == .string("queryPlanner"))
        #expect(request["explain"]?["find"] == .string("orders") && request["explain"]?["limit"] == .int(3))
        #expect(transport.closeCount == 1)
    }

    @Test func aMeasurementHasTheTimeLimit() async throws {
        let transport = MongoStubTransport(handlers: [helloHandler, { _ in okReply() }])
        _ = try await explain(transport).run(find, measuring: .seconds(5))
        let request = try #require(requests(transport).first)
        #expect(request["verbosity"] == .string("executionStats") && request["maxTimeMS"] == .int(5_000))
    }

    @Test(arguments: ["$out", "$merge"]) func aQueryThatWritesIsPlannedAndNeverMeasured(stage: String) async throws {
        let query = DataSourceQuery.mongoAggregate(collection: "orders", pipeline: [.object([(stage, .string("copy"))])])
        let transport = MongoStubTransport(handlers: [helloHandler, { _ in okReply() }])
        await #expect(throws: DataSourceError.self) { try await explain(transport).run(query, measuring: .seconds(5)) }
        #expect(transport.sentCommands.isEmpty)
        _ = try await explain(transport).run(query, measuring: nil)
        #expect(requests(transport).map { $0["verbosity"] } == [.string("queryPlanner")])
    }

    private func answer(_ query: DataSourceQuery, _ fields: [(String, BerryDocument)], isRefusal: Bool = false) async throws {
        let reply: BerryDocument = isRefusal ? .object([("ok", .double(0))] + fields) : okReply(fields)
        let transport = MongoStubTransport(handlers: [helloHandler, { _ in reply }])
        _ = try await explain(transport).run(query, measuring: .seconds(5))
    }

    /// A find is answered with `ok: 1` and an aggregation with `ok: 0`.
    @Test func theTimeLimitIsToldInBothForms() async throws {
        let failed = BerryDocument.object([
            ("executionSuccess", .bool(false)), ("errorMessage", .string("operation exceeded time limit")), ("errorCode", .int(50)),
        ])
        await #expect(throws: ExplainEnded.timeLimit(.seconds(5))) { try await answer(find, [("executionStats", failed)]) }
        let refusal: [(String, BerryDocument)] = [("errmsg", .string("operation exceeded time limit")), ("code", .int(50))]
        await #expect(throws: ExplainEnded.timeLimit(.seconds(5))) { try await answer(find, refusal, isRefusal: true) }
    }

    @Test func whatEndedAMeasurementIsAnError() async throws {
        let failed = BerryDocument.object([
            ("executionSuccess", .bool(false)), ("errorMessage", .string("operation was interrupted")), ("errorCode", .int(11_601)),
        ])
        let cursor = BerryDocument.object([("$cursor", .object([("executionStats", failed)]))])
        let answers: [[(String, BerryDocument)]] = [
            [("executionStats", failed)],
            [("stages", .array([cursor]))],
            [("shards", .object([("sha", .object([("executionStats", failed)]))]))],
        ]
        for fields in answers {
            do {
                try await answer(find, fields)
                Issue.record("a query that failed gave a plan")
            } catch DataSourceError.queryFailed(let message) {
                #expect(message == "operation was interrupted")
            }
        }
    }

    /// The answer repeats the query, whose fields can have any name.
    @Test func aFieldOfTheQueryIsNoFailure() async throws {
        let filter = BerryDocument.object([("executionSuccess", .bool(false))])
        try await answer(find, [
            ("executionStats", .object([("executionSuccess", .bool(true))])),
            ("command", .object([("find", .string("runs")), ("filter", filter)])),
        ])
    }
}
