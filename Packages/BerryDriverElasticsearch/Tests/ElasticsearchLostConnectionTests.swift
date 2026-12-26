import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverElasticsearch

@Suite("Elasticsearch requests on a connection the server closes")
struct ElasticsearchLostConnectionTests {
    private static let answer = #"{"indices":[],"_id":"1","hits":{"hits":[{"_id":"1","_source":{}}]}}"#

    /// A connection that has one open socket to `server`.
    private func connection(to server: LoopbackHTTPStub) async throws -> ElasticsearchConnection {
        let connection = try ElasticsearchConnection(config: ConnectionConfig(
            driver: .elasticsearch, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))
        _ = try await within { try await connection.listCollections() }
        return connection
    }

    @Test("A search is a POST that only reads, so it is sent once more")
    func searchIsSentOnceMore() async throws {
        let server = try LoopbackHTTPStub.droppingReusedConnections(answering: Self.answer)
        defer { server.stop() }
        let connection = try await connection(to: server)

        let found = try await within {
            var count = 0
            for try await event in connection.query(.esSearch(index: "i", query: .null, from: 0, size: 10)) {
                if case .items(let documents) = event { count += documents.count }
            }
            return count
        }

        #expect(found == 1)
        #expect(server.requests(to: "/_search").last?.connection == 2)
    }

    @Test("Writes to a known document are sent once more", arguments: [
        DataSourceChangeSet.insert(collection: "i", document: .object([("_id", .string("1")), ("a", .int(1))])),
        .update(collection: "i", id: .string("1"), patch: .object([("a", .int(1))])),
        .delete(collection: "i", id: .string("1")),
    ])
    func writeToAKnownDocument(change: DataSourceChangeSet) async throws {
        let server = try LoopbackHTTPStub.droppingReusedConnections(answering: Self.answer)
        defer { server.stop() }
        let connection = try await connection(to: server)

        _ = try await within { try await connection.write(change) }

        #expect(server.requests(to: "/i/").last?.connection == 2)
    }

    @Test func aDocumentIsReadByItsID() async throws {
        let answers = [
            "/i/": #"{"docs":[{"_index":"i","_id":"1","found":true,"_source":{"a":1}}]}"#,
            "/gone/": #"{"docs":[{"_index":"gone","_id":"1","found":false}]}"#,
            "/closed/": #"{"docs":[{"_index":"closed","_id":"1","error":{"type":"x","reason":"index is closed"}}]}"#,
        ]
        let server = try LoopbackHTTPStub { request in
            .answer(answers.first { request.line.contains($0.key) }?.value ?? Self.answer)
        }
        defer { server.stop() }
        let connection = try await connection(to: server)

        let stored = try await within { try await connection.document(.string("1"), in: "i") }
        #expect(stored?["_source"] == .object([("a", .int(1))]))
        let request = try #require(server.requests(to: "/i/_mget").first)
        #expect(String(decoding: request.body, as: UTF8.self) == #"{"docs":[{"_id":"1"}]}"#)
        // Without this a server from 9.2 on leaves the vectors out.
        #expect(request.line.contains("_source_exclude_vectors=false"))
        let gone = try await within { try await connection.document(.string("1"), in: "gone") }
        #expect(gone == nil)
        await #expect(throws: DataSourceError.self) {
            try await within { try await connection.document(.string("1"), in: "closed") }
        }
    }

    /// A server before 9.2 does not know the parameter and leaves no vectors
    /// out. After any other refusal they would be missing without a word.
    @Test func onlyAServerThatDoesNotKnowVectorsIsAskedWithoutThem() async throws {
        let unknown = #"request [/old/_mget] contains unrecognized parameter: [_source_exclude_vectors]"#
        let server = try LoopbackHTTPStub { request in
            guard request.line.contains("/_mget") else { return .answer(Self.answer) }
            if request.line.contains("/old/_mget?") { return .answer(#"{"error":{"reason":"\#(unknown)"}}"#, status: 400) }
            if request.line.contains("/other/_mget?") { return .answer(#"{"error":{"reason":"no"}}"#, status: 400) }
            return .answer(#"{"docs":[{"_id":"1","found":true,"_source":{"a":[0.5]}}]}"#)
        }
        defer { server.stop() }
        let connection = try await connection(to: server)
        let stored = try await within { try await connection.document(.string("1"), in: "old") }
        #expect(stored?["_source"] == .object([("a", .array([.double(0.5)]))]))
        await #expect(throws: DataSourceError.self) {
            try await within { try await connection.document(.string("1"), in: "other") }
        }
        #expect(server.requests(to: "/other/_mget").count == 1)
    }

    private static let version = ElasticsearchDocumentID.Version(sequenceNumber: 7, primaryTerm: 2)

    /// The connection is lost after the first update was sent. The one that is
    /// sent once more finds another version and overwrites nothing. That is
    /// the version of the first update or of somebody else, so the outcome is
    /// not known.
    @Test func anUpdateSentOnceMoreAsksForTheSameVersion() async throws {
        let server = try LoopbackHTTPStub { request in
            guard request.line.contains("/_update/") else { return .answer(Self.answer) }
            return request.earlier == 0 ? .close : .answer(#"{"error":{"reason":"version conflict"}}"#, status: 409)
        }
        defer { server.stop() }
        let connection = try await connection(to: server)
        let id = ElasticsearchDocumentID(id: "1", condition: .version(Self.version)).document
        do {
            _ = try await within {
                try await connection.write(.update(collection: "i", id: id, patch: .object([("a", .int(1))])))
            }
            Issue.record("expected an error")
        } catch DataSourceError.connectionLost(let detail) {
            #expect(detail.contains("not known whether"))
        }
        let requests = server.requests(to: "/i/_update/1?")
        #expect(requests.count == 2)
        #expect(requests.allSatisfy { $0.line.contains("if_seq_no=7&if_primary_term=2") })
    }

    /// The document that is there stays, and the insert says that it made
    /// none.
    @Test func aNewDocumentDoesNotReplaceOne() async throws {
        let server = try LoopbackHTTPStub { request in
            guard request.line.hasPrefix("PUT ") else { return .answer(Self.answer) }
            return .answer(#"{"error":{"reason":"document already exists"}}"#, status: 409)
        }
        defer { server.stop() }
        let connection = try await connection(to: server)
        func insert(_ condition: ElasticsearchDocumentID.Condition) async throws -> DataSourceWriteResult {
            let id = ElasticsearchDocumentID(id: "1", condition: condition).document
            let document = BerryDocument.object([("_id", id), ("a", .int(1))])
            return try await within { try await connection.write(.insert(collection: "i", document: document)) }
        }
        let result = try await insert(.isNew)
        #expect(result.affectedCount == 0 && result.insertedID == nil)
        let sent = try #require(server.requests(to: "/i/_doc/1?").first)
        #expect(sent.line.contains("op_type=create"))
        #expect(!String(decoding: sent.body, as: UTF8.self).contains("_id"))
        // Any other refusal stays an error.
        await #expect(throws: DataSourceError.self) { _ = try await insert(.none) }
    }

    /// An id can be an object with an index in it, which a script writes.
    @Test func anInsertGoesToTheIndexThatItNames() async throws {
        let server = try LoopbackHTTPStub { _ in .answer(Self.answer) }
        defer { server.stop() }
        let connection = try await connection(to: server)
        let id = ElasticsearchDocumentID(id: "1", index: "other", routing: "r").document
        let document = BerryDocument.object([("_id", id), ("a", .int(1))])
        _ = try await within { try await connection.write(.insert(collection: "logs", document: document)) }
        #expect(server.requests(to: "/other/").isEmpty)
        #expect(server.requests(to: "/logs/_doc/1?").first?.line.contains("routing=r") == true)
    }

    @Test func aDeleteAsksForTheVersionThatWasRead() async throws {
        let server = try LoopbackHTTPStub { request in
            guard request.line.hasPrefix("DELETE ") else { return .answer(Self.answer) }
            return request.line.contains("/_doc/gone?")
                ? .answer(#"{"result":"not_found"}"#, status: 404)
                : .answer(#"{"error":{"reason":"version conflict"}}"#, status: 409)
        }
        defer { server.stop() }
        let connection = try await connection(to: server)
        func delete(_ id: String, _ condition: ElasticsearchDocumentID.Condition) async throws -> Int {
            let target = ElasticsearchDocumentID(id: id, condition: condition).document
            return try await within { try await connection.write(.delete(collection: "i", id: target)) }.affectedCount
        }
        for id in ["changed", "gone"] {
            let count = try await delete(id, .version(Self.version))
            #expect(count == 0)
            let request = try #require(server.requests(to: "/i/_doc/\(id)?").first)
            #expect(request.line.contains("if_seq_no=7&if_primary_term=2"))
            // Without a version the refusal is an error, as before.
            await #expect(throws: DataSourceError.self) { _ = try await delete(id, .none) }
        }
        let sent = server.requests.count
        await #expect(throws: DataSourceError.self) { _ = try await delete("changed", .version(nil)) }
        #expect(server.requests.count == sent)
    }

    /// Only a write that asks for a version can find another one.
    @Test func anUpdateThatIsRefusedIsAnErrorWithoutACondition() async throws {
        let server = try LoopbackHTTPStub { request in
            request.line.contains("/_update/") ? .answer(#"{"error":{"reason":"no"}}"#, status: 409) : .answer(Self.answer)
        }
        defer { server.stop() }
        let connection = try await connection(to: server)
        let patch = BerryDocument.object([("a", .int(1))])
        await #expect(throws: DataSourceError.self) {
            _ = try await within { try await connection.write(.update(collection: "i", id: .string("1"), patch: patch)) }
        }
        let sent = server.requests.count
        let unknown = ElasticsearchDocumentID(id: "1", condition: .version(nil)).document
        await #expect(throws: DataSourceError.self) {
            _ = try await within { try await connection.write(.update(collection: "i", id: unknown, patch: patch)) }
        }
        #expect(server.requests.count == sent)
    }

    @Test func theRoutingAndTheIndexGoWithEachRequest() async throws {
        let read = """
            {"docs":[{"_index":"logs-1","_id":"1","_routing":"a+b","_seq_no":7,"_primary_term":2,"found":true,"_source":{}}]}
            """
        let server = try LoopbackHTTPStub { .answer($0.line.contains("_mget") ? read : Self.answer) }
        defer { server.stop() }
        let connection = try await connection(to: server)
        let id = ElasticsearchDocumentID(id: "1", index: "logs-1", routing: "a+b")
        let stored = try #require(try await within { try await connection.document(id.document, in: "logs") })
        var versioned = id
        versioned.condition = .version(Self.version)
        #expect(ElasticsearchDocumentID(stored) == versioned)
        let target = versioned.document
        _ = try await within {
            try await connection.write(.update(collection: "logs", id: target, patch: .object([("a", .int(1))])))
        }
        _ = try await within { try await connection.write(.delete(collection: "logs", id: id.document)) }
        let lookup = try #require(server.requests(to: "POST /logs-1/_mget?").first)
        #expect(String(decoding: lookup.body, as: UTF8.self).contains(#""routing":"a+b""#))
        for path in ["POST /logs-1/_update/1?", "DELETE /logs-1/_doc/1?"] {
            let request = try #require(server.requests(to: path).first, "\(path)")
            #expect(request.line.contains("routing=a%2Bb"))
        }
    }

    /// The first page is there, and its point in time is gone when the next
    /// one is asked for.
    @Test func aPageAskedForTooLateSaysWhy() async throws {
        let hits = (0..<ElasticsearchConnection.batchSize).map { #"{"_id":"\#($0)","_source":{},"sort":[\#($0)]}"# }.joined(separator: ",")
        let server = try LoopbackHTTPStub { request in
            if request.line.contains("/_pit?") { return .answer(#"{"id":"p"}"#) }
            guard request.line.contains("/_search") else { return .answer(Self.answer) }
            if String(decoding: request.body, as: UTF8.self).contains("search_after") {
                return .answer(#"{"error":{"reason":"No search context found for id [5]"}}"#, status: 404)
            }
            return .answer(#"{"hits":{"hits":[\#(hits)]}}"#)
        }
        defer { server.stop() }
        let connection = try await connection(to: server)
        func scroll(_ token: String?) async throws -> String? {
            try await within {
                var next: String?
                for try await event in connection.query(.esScroll(index: "i", query: .null, pageToken: token)) {
                    if case .complete(let stats) = event { next = stats.nextPageToken }
                }
                return next
            }
        }
        let token = try #require(try await scroll(nil))
        do {
            _ = try await scroll(token)
            Issue.record("the page was read")
        } catch {
            #expect(error.localizedDescription == DataSourceError.expiredPage.localizedDescription)
        }
    }

    /// Sent again, the insert would add a second document under another id,
    /// and the deletes would take what was written in between.
    @Test("Other writes are sent once and say that their outcome is unknown", arguments: [
        DataSourceChangeSet.insert(collection: "i", document: .object([("a", .int(1))])),
        .deleteByFilter(collection: "i", filter: .object([]), multi: true),
        .dropCollection(collection: "i"),
    ])
    func otherWrites(change: DataSourceChangeSet) async throws {
        let server = try LoopbackHTTPStub { $0.line.contains(" /i") ? .close : .answer(Self.answer) }
        defer { server.stop() }
        let connection = try await connection(to: server)

        do {
            _ = try await within { try await connection.write(change) }
            Issue.record("expected an error")
        } catch DataSourceError.connectionLost(let detail) {
            #expect(detail.contains("not known whether"))
        }
        #expect(server.requests(to: " /i").count == 1)
    }

    /// A document without an id is never taken for all documents.
    @Test(arguments: [BerryDocument.null, .string(""), .object([])])
    func deleteWithoutAnIDSendsNothing(_ empty: BerryDocument) async throws {
        let server = try LoopbackHTTPStub.droppingReusedConnections(answering: Self.answer)
        defer { server.stop() }
        let connection = try await connection(to: server)
        do {
            _ = try await within { try await connection.write(.delete(collection: "i", id: empty)) }
            Issue.record("expected an error")
        } catch DataSourceError.deleteWithoutID {}
        #expect(server.requests(to: " /i").isEmpty)
    }
}
