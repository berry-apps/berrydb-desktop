import BerryDataSourceKit
import Foundation

/// Pages of a collection in a chosen order.
///
/// Each is a `find` of its own with `skip` and `limit`, so nothing stays open
/// on the server while a person reads. The next page cannot be asked for with
/// "greater than the last value" instead: a comparison in a query only finds
/// values of the type it compares with, while a sort goes across types and
/// puts a missing field beside `null`
/// (https://www.mongodb.com/docs/manual/reference/bson-type-comparison-order/),
/// so documents would be left out.
extension MongoConnection: DocumentPaging {
    public nonisolated func page(_ request: DocumentPageRequest) -> AsyncThrowingStream<DataSourceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task { await self.readPage(request, continuation: continuation) }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func readPage(
        _ request: DocumentPageRequest, continuation: AsyncThrowingStream<DataSourceEvent, Error>.Continuation
    ) async {
        let clock = ContinuousClock()
        let started = clock.now
        do {
            guard !isClosed else { throw DataSourceError.notConnected }
            let reply = try await client.runCommand(Self.findCommand(for: request), database: database, skipsWhenCancelled: true)
            let cursor = reply["cursor"]
            guard case .array(let documents)? = cursor?["firstBatch"] else {
                throw DataSourceError.queryFailed("Reply had no cursor field")
            }
            // Open when the documents of the page are too large for one
            // reply. What is left is read with the next page.
            let cursorID = cursor?["id"]?.integer ?? 0
            if cursorID != 0 { await closeCursor(cursorID, of: request.collection) }
            let page = Array(documents.prefix(request.size))
            let hasMore = documents.count > request.size || cursorID != 0
            if !page.isEmpty { continuation.yield(.items(page)) }
            let next = request.skip + page.count
            continuation.yield(.complete(DataSourceStats(
                itemsReturned: page.count, duration: clock.now - started, nextPageToken: hasMore ? String(next) : nil
            )))
            continuation.finish()
        } catch {
            continuation.finish(throwing: error)
        }
    }

    /// Asks for one document more than the page has, which tells whether
    /// there are others.
    static func findCommand(for request: DocumentPageRequest) -> BerryDocument {
        let wanted = BerryDocument.int(Int64(request.size + 1))
        // The tag stands in front, since the server cuts a long command where
        // it lists what it runs.
        var fields: [(String, BerryDocument)] = [
            ("find", .string(request.collection)), ("comment", .string(request.tag)),
            ("filter", request.filter), ("sort", sortDocument(request.sort)),
        ]
        if request.skip > 0 { fields.append(("skip", .int(Int64(request.skip)))) }
        fields.append(("limit", wanted))
        fields.append(("batchSize", wanted))
        return .object(fields)
    }

    private static func sortDocument(_ sort: DocumentSort?) -> BerryDocument {
        guard let sort else { return .object([("_id", .int(1))]) }
        let direction = BerryDocument.int(sort.ascending ? 1 : -1)
        guard sort.field != "_id" else { return .object([("_id", direction)]) }
        return .object([(sort.field, direction), ("_id", .int(1))])
    }

    private func closeCursor(_ id: Int64, of collection: String) async {
        let command = BerryDocument.object([("killCursors", .string(collection)), ("cursors", .array([.int64(id)]))])
        // The server closes one it does not hear about again by itself.
        _ = try? await client.runCommand(command, database: database)
    }

    /// An entry without the option is of a collection that compares byte by
    /// byte (https://www.mongodb.com/docs/manual/reference/command/listCollections/).
    public func hasOwnCollation(_ collection: String) async -> Bool {
        guard !isClosed else { return true }
        let command = BerryDocument.object([
            ("listCollections", .int(1)), ("filter", .object([("name", .string(collection))])),
        ])
        let reply = try? await client.runCommand(command, database: database)
        guard case .array(let entries)? = reply?["cursor"]?["firstBatch"],
              let entry = entries.first(where: { $0["name"] == .string(collection) })
        else { return true }
        return (entry["options"]?["collation"] ?? .null) != .null
    }

    /// Without a query the server answers from what it knows about the
    /// collection and reads no documents
    /// (https://www.mongodb.com/docs/manual/reference/command/count/). It has
    /// to read those of a view, hence the time limit.
    public func estimatedCount(of collection: String) async -> Int64? {
        guard !isClosed else { return nil }
        let command = BerryDocument.object([("count", .string(collection)), ("maxTimeMS", .int(1000))])
        let reply = try? await client.runCommand(command, database: database)
        // A shard may count with a double.
        if case .double(let count)? = reply?["n"] { return Int64(exactly: count) }
        return reply?["n"]?.integer
    }
}
