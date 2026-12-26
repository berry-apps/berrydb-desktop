import BerryDataSourceKit
import BerryDriverKit
import Foundation

/// Asks a server how it runs one query, and ends that on the server when
/// nobody waits for it any longer.
actor MongoExplain {
    typealias Connect = @Sendable () async throws -> MongoWireClient

    private struct Failure {
        var message: String
        var code: Int64?
    }

    private let connect: Connect
    private let database: String
    /// The session the query runs in. A user may end their own without a
    /// privilege, and with it what runs in it, while a closed connection does
    /// not end an `explain` (tried on 7.0.50 and 9.0.9).
    private let session: BerryDocument
    private var isOver = false

    /// For a server that only chooses a plan.
    static let planningLimit: Duration = .seconds(60)

    /// `MaxTimeMSExpired`
    /// (https://github.com/mongodb/mongo/blob/v8.0/src/mongo/base/error_codes.yml).
    private static let tookTooLong: Int64 = 50

    init(database: String, connect: @escaping Connect) {
        self.database = database
        self.connect = connect
        let id = withUnsafeBytes(of: UUID().uuid) { Data($0) }
        session = .object([("id", .bson(.binary(subtype: 4, id)))])
    }

    func run(_ query: DataSourceQuery, measuring limit: Duration?) async throws -> BerryDocument {
        let command = try Self.command(for: query)
        if limit != nil, !DataSourceDangerGuard.classify(query, display: "").isEmpty {
            throw DataSourceError.unsupported("a query that writes is not run to be measured")
        }
        let time = limit ?? Self.planningLimit
        let milliseconds = Int64(time / Duration.milliseconds(1))
        let request = BerryDocument.object([
            ("explain", command), ("verbosity", .string(limit == nil ? "queryPlanner" : "executionStats")),
            // The server takes 0 for no limit.
            ("maxTimeMS", .int(max(1, milliseconds))), ("lsid", session),
        ])
        let client = try await connect()
        guard !Task.isCancelled else {
            await client.close()
            throw CancellationError()
        }
        let work = Task { [database] in try await client.reply(to: request, database: database) }
        let result = await withTaskCancellationHandler {
            await work.result
        } onCancel: {
            Task { await self.end(client) }
        }
        isOver = true
        await client.close()
        try Task.checkCancellation()
        let reply = try result.get()
        guard let failure = Self.failure(in: reply) else { return reply }
        if let limit, failure.code == Self.tookTooLong { throw ExplainEnded.timeLimit(limit) }
        throw DataSourceError.queryFailed(failure.message)
    }

    /// Asked again until the query is over, since the server may not have
    /// begun it yet, and 9.0.9 took up to 3.3 s to end one with JavaScript. In
    /// the end the connection is closed, and the time limit ends the query.
    private func end(_ client: MongoWireClient) async {
        if let other = try? await connect() {
            let request = BerryDocument.object([("killSessions", .array([session]))])
            for _ in 0..<20 where !isOver {
                _ = try? await other.reply(to: request, database: "admin")
                try? await Task.sleep(for: .milliseconds(300))
            }
            await other.close()
        }
        if !isOver { await client.close() }
    }

    static func command(for query: DataSourceQuery) throws -> BerryDocument {
        switch query {
        case .mongoFind(let collection, let filter, let projection, let limit):
            return MongoWireClient.findCommand(collection: collection, filter: filter, projection: projection, limit: limit)
        case .mongoAggregate(let collection, let pipeline):
            return MongoWireClient.aggregateCommand(collection: collection, pipeline: pipeline)
        case .mongoListIndexes, .qdrantSearch, .qdrantScroll, .esSearch, .esScroll:
            throw DataSourceError.unsupported("only find and aggregate have a plan")
        }
    }

    /// Why the server gave no plan, or did not run the query to its end.
    private static func failure(in reply: BerryDocument) -> Failure? {
        if let message = MongoWireClient.refusal(in: reply) { return Failure(message: message, code: reply["code"]?.integer) }
        // A find that failed while it was measured is answered with `ok: 1`
        // and an aggregation with `ok: 0` (observed on 7.0.50 and 9.0.9). The
        // rest of the answer holds the values of the query, which can have
        // any name, and is not searched.
        var answers = [reply]
        if case .object(let shards)? = reply["shards"] { answers += shards.map { $0.1 } }
        var parts: [BerryDocument] = []
        for answer in answers {
            var plan = answer
            if case .array(let stages)? = answer["stages"], let cursor = stages.first?["$cursor"] { plan = cursor }
            guard let stats = plan["executionStats"] else { continue }
            parts.append(stats)
            if case .array(let shards)? = stats["executionStages"]?["shards"] { parts += shards }
        }
        guard let failed = parts.first(where: { $0["executionSuccess"] == .bool(false) }) else { return nil }
        var message = "The query did not run to its end"
        if case .string(let text)? = failed["errorMessage"], !text.isEmpty { message = text }
        return Failure(message: message, code: failed["errorCode"]?.integer)
    }
}

extension MongoConnection: QueryExplaining {
    public nonisolated func explain(_ query: DataSourceQuery, measuring limit: Duration?) async throws -> String {
        guard await !isClosed else { throw DataSourceError.notConnected }
        let explain = MongoExplain(database: database) { [config] in
            let client = try MongoWireClient(config: config)
            try await client.connect()
            return client
        }
        return ExtendedJSON.text(try await explain.run(query, measuring: limit), indented: true)
    }
}
