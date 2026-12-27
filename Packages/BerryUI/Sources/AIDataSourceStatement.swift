import BerryAI
import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import Foundation

/// One statement the assistant proposed for a document, vector or search
/// connection: what it resolves to, what the write gate asks for it, and
/// how it runs. A write goes through `DataSourceWriteGate` like a write
/// from the workspace, so the assistant's approval card answers the gate
/// and cannot stand in for it.
enum AIDataSourceStatement {
    /// What the model is told when the gate did not approve a write.
    static let notApprovedMessage = "Write was not approved"

    enum Resolved {
        case read(DataSourceQuery)
        /// `reportsAsBatch` keeps the result shape the tool has always
        /// returned: MongoDB's `insertMany` reports a count even for one
        /// document, while a vector or search script reports a single
        /// change as one write.
        case write([DataSourceChangeSet], collection: String, reportsAsBatch: Bool)
        /// No statement in the text.
        case empty
    }

    /// Vector and search stores have no shell syntax: their statements are
    /// the JSON scripts of the query tabs, which `MongoShellParser` cannot
    /// read. A document store runs the first statement of a shell script.
    static func resolve(_ sql: String, kind: DataSourceKind) throws -> Resolved {
        switch kind {
        case .vector:
            let query = try QdrantQueryScript.parse(sql)
            return resolved(readQuery: query.readQuery, changeSets: query.changeSets, collection: query.collection)
        case .search:
            let query = try ElasticsearchQueryScript.parse(sql)
            return resolved(readQuery: query.readQuery, changeSets: query.changeSets, collection: query.index)
        case .document:
            guard let action = try mongoAction(sql) else { return .empty }
            return resolved(action)
        }
    }

    /// The level the write gate asks for `sql` on `session`, which the
    /// assistant's card shows: `.safe` for a read and for text that does
    /// not parse, since neither reaches the gate. An aggregation that
    /// writes is a query to the connection and a write to the gate.
    static func danger(of sql: String, on session: DataSourceSession) -> DangerLevel {
        DataSourceWriteGate.level(for: operations(of: sql, on: session), on: session)
    }

    /// The writes in `sql`, for the card that asks about it.
    static func operations(of sql: String, on session: DataSourceSession) -> [ClassifiedOperation] {
        switch try? resolve(sql, kind: session.kind) {
        case .write(let changes, _, _)?: changes.flatMap { DataSourceWriteGate.operations(for: $0, kind: session.kind) }
        case .read(let query)?: DataSourceWriteGate.operations(for: query)
        case .empty?, nil: []
        }
    }

    /// Whether the read-only mode of `session` refuses `sql`.
    static func isRefused(_ sql: String, on session: DataSourceSession) -> Bool {
        guard session.protection.isReadOnly else { return false }
        return switch try? resolve(sql, kind: session.kind) {
        case .write?: true
        case .read(let query)?: ReadOnlyMode.refusal(of: DataSourceWriteGate.operations(for: query, on: session)) != nil
        case .empty?, nil: false
        }
    }

    /// Runs `sql`. `card` is the answer of the approval card the statement
    /// got, which the gate is asked through; a write the gate does not
    /// approve fails with `notApprovedMessage` and nothing is written.
    @MainActor
    static func run(
        _ sql: String, on session: DataSourceSession, lease: AIExecutionLease, autoRun: Bool,
        card: AIApprovalCardPrompter, onRefreshSchema: @MainActor () -> Void
    ) async -> AIDirectStatementResult {
        do {
            let statement: Resolved
            if session.kind == .document {
                guard let action = try mongoAction(sql) else { return noStatement }
                if let refusal = AutoRunWriteGuard.refusal(for: action, autoRun: autoRun) {
                    return .payload(["error": refusal])
                }
                statement = resolved(action)
            } else {
                statement = try resolve(sql, kind: session.kind)
            }
            switch statement {
            case .empty:
                return noStatement
            case .read(let query):
                return try await read(query, on: session, lease: lease, card: card)
            case .write(let changes, let collection, let reportsAsBatch):
                return try await write(
                    changes, collection: collection, reportsAsBatch: reportsAsBatch,
                    on: session, lease: lease, card: card, onRefreshSchema: onRefreshSchema
                )
            }
        } catch {
            return .payload(["error": error.localizedDescription])
        }
    }

    private static var noStatement: AIDirectStatementResult {
        .payload(["error": "No statement found in script"])
    }

    private static func mongoAction(_ sql: String) throws -> MongoShellAction? {
        guard let first = try MongoShellParser.parse(sql).first else { return nil }
        return try MongoShellResolver.resolve(first)
    }

    private static func resolved(_ action: MongoShellAction) -> Resolved {
        switch action {
        case .query(let query):
            return .read(query)
        case .write(let change):
            return .write([change], collection: change.collection, reportsAsBatch: false)
        case .writeMany(let changes):
            return .write(changes, collection: changes.first?.collection ?? "", reportsAsBatch: true)
        }
    }

    private static func resolved(
        readQuery: DataSourceQuery?, changeSets: [DataSourceChangeSet]?, collection: String
    ) -> Resolved {
        if let readQuery { return .read(readQuery) }
        guard let changeSets, !changeSets.isEmpty else { return .empty }
        return .write(changeSets, collection: collection, reportsAsBatch: changeSets.count != 1)
    }

    /// What the model is told about the answer to a read.
    struct ReadSummary {
        private static let sampleLimit = 10

        /// Whether the answer has points, and those came without vectors.
        private let hasPoints: Bool
        private let leavesOutVectors: Bool
        private var sample: [BerryDocument] = []
        private var count = 0
        private var stats: DataSourceStats?

        init(of query: DataSourceQuery) {
            switch query {
            case .qdrantSearch(_, let vector, _, _, _): (hasPoints, leavesOutVectors) = (true, !vector.loadsVectors)
            case .qdrantScroll(_, _, _, let withVectors): (hasPoints, leavesOutVectors) = (true, !withVectors)
            default: (hasPoints, leavesOutVectors) = (false, false)
            }
        }

        mutating func add(_ event: DataSourceEvent) {
            switch event {
            case .items(let documents):
                count += documents.count
                let shown = documents.prefix(Self.sampleLimit - sample.count)
                sample += hasPoints ? shown.map(AIDataSourceStatement.withReadableID) : Array(shown)
            case .complete(let complete):
                stats = complete
            }
        }

        var payload: [String: Any] {
            var payload: [String: Any] = [
                "executed": true, "result_count": count, "sample": sample.map { ["document": "\($0)"] },
            ]
            if let aggregations = stats?.aggregations { payload["aggregations"] = aggregations }
            if stats?.isCutShort == true { payload["more_available"] = true }
            if let missing = stats?.missing { payload["incomplete"] = missing.localizedDescription }
            // A point without `vector` would look like one that has none.
            if leavesOutVectors, count > 0 {
                payload["note"] = "The vectors of these points were left out. Add \"with_vector\": true to the script to read them."
            }
            return payload
        }
    }

    /// `point` with a number in the upper half of the ids as text. As the
    /// document has it, it is negative and the id of no point; a script takes
    /// the text.
    private static func withReadableID(_ point: BerryDocument) -> BerryDocument {
        guard case .object(let fields) = point else { return point }
        return .object(fields.map { name, value in (name, name == "id" ? readableID(value) : value) })
    }

    private static func readableID(_ id: BerryDocument) -> BerryDocument {
        guard case .int(let number) = id, number < 0, let point = PointID(id) else { return id }
        return .string(point.text)
    }

    @MainActor
    private static func read(
        _ query: DataSourceQuery, on session: DataSourceSession, lease: AIExecutionLease, card: AIApprovalCardPrompter
    ) async throws -> AIDirectStatementResult {
        guard lease.isValid else { return .denied }
        guard let stream = await DataSourceWriteGate.stream(query, on: session, presenter: card) else {
            return .failed(notApprovedMessage)
        }
        var summary = ReadSummary(of: query)
        for try await event in stream {
            guard lease.isValid else { return .denied }
            summary.add(event)
        }
        guard lease.isValid else { return .denied }
        return .payload(summary.payload)
    }

    /// One approval for every change of the statement, so `insertMany`
    /// asks once, then each change in order.
    @MainActor
    private static func write(
        _ changes: [DataSourceChangeSet], collection: String, reportsAsBatch: Bool,
        on session: DataSourceSession, lease: AIExecutionLease,
        card: AIApprovalCardPrompter, onRefreshSchema: @MainActor () -> Void
    ) async throws -> AIDirectStatementResult {
        guard lease.isValid else { return .denied }
        try changes.forEach(DataSourceDangerGuard.requireDocumentID)
        guard let authorization = await DataSourceWriteGate.authorize(changes, on: session, presenter: card) else {
            return .failed(notApprovedMessage)
        }
        defer { authorization.finish() }
        var count = 0
        var lastResult: DataSourceWriteResult?
        for change in changes {
            guard lease.isValid else { return .denied }
            lastResult = try await DataSourceWriteGate.write(change, on: session, authorization: authorization)
            count += 1
        }
        guard lease.isValid else { return .denied }
        onRefreshSchema()
        if !reportsAsBatch, var lastResult {
            if session.kind == .vector {
                lastResult = DataSourceWriteResult(
                    affectedCount: lastResult.affectedCount, insertedID: lastResult.insertedID.map(readableID)
                )
            }
            return .payload(["executed": true, "type": "write", "collection": collection, "result": "\(lastResult)"])
        }
        return .payload(["executed": true, "type": "writeMany", "count": count])
    }
}
