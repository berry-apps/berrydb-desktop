import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverElasticsearch

@Suite("Elasticsearch indexes made again")
struct ElasticsearchDefinitionTests {
    private static let index = #"""
        {"aliases":{"shop":{}},"mappings":{"dynamic":"strict","properties":{"title":{"type":"text","analyzer":"my"},"at":{"type":"date"}}},
         "settings":{"index":{"uuid":"x","creation_date":"1","provided_name":"things","version":{"created":"9"},"number_of_shards":"2",
          "analysis":{"analyzer":{"my":{"type":"simple"}}},"default_pipeline":"stamp",
          "blocks":{"write":"true","read_only_allow_delete":"true"}}}}
        """#

    private func definition() throws -> BerryDocument {
        let json = try JSONSerialization.jsonObject(with: Data(Self.index.utf8)) as? [String: Any]
        return ElasticsearchWire.definition(fromIndexJSON: try #require(json))
    }

    @Test func aDefinitionLeavesOutWhatTheServerSets() throws {
        let settings = ElasticsearchWire.settings(of: try definition())
        #expect(Set(settings.map(\.name)) == [
            "index.number_of_shards", "index.analysis", "mappings.dynamic", "mappings.properties.title", "mappings.properties.at",
            "aliases.shop",
        ])
        let late = ElasticsearchWire.lateSettings(of: try definition())
        #expect(late.map(\.name) == ["default_pipeline", "blocks"])
        #expect(late.last?.value == .object([("write", .string("true"))]))
    }

    @Test func theRequestHasEverySettingInItsPlace() throws {
        let body = ElasticsearchWire.createBody(ElasticsearchWire.settings(of: try definition()))
        let expected = try JSONSerialization.jsonObject(with: Data(#"""
            {"aliases":{"shop":{}},"mappings":{"dynamic":"strict","properties":{"title":{"type":"text","analyzer":"my"},"at":{"type":"date"}}},
             "settings":{"index":{"number_of_shards":"2","analysis":{"analyzer":{"my":{"type":"simple"}}}}}}
            """#.utf8)) as? NSDictionary
        #expect(body as NSDictionary == expected)
    }

    /// The document as a search returns it, with an id that has a slash.
    @Test func aDocumentGoesBackUnderItsIDAndItsRouting() async throws {
        let server = try LoopbackHTTPStub { _ in .answer(#"{"_id":"a/b ü"}"#) }
        defer { server.stop() }
        let connection = try ElasticsearchConnection(config: ConnectionConfig(
            driver: .elasticsearch, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))
        let hit = try #require(try JSONSerialization.jsonObject(with: Data(
            #"{"_id":"a/b ü","_routing":"r+1","_source":{"name":"ann"}}"#.utf8
        )) as? [String: Any])
        let document = ElasticsearchWire.document(fromHitJSON: hit)
        _ = try await within { try await connection.write(.insert(collection: "things", document: document)) }
        let request = try #require(server.requests.first)
        #expect(request.line.hasPrefix("PUT /things/_doc/a%2Fb%20%C3%BC?"))
        #expect(request.line.contains("routing=r%2B1"))
        #expect(String(decoding: request.body, as: UTF8.self) == #"{"name":"ann"}"#)
    }

    @Test func aForbiddenReadIsToldFromAFailedOne() async throws {
        let server = try LoopbackHTTPStub { _ in .answer(#"{"error":{"reason":"action is unauthorized"},"status":403}"#, status: 403) }
        defer { server.stop() }
        let connection = try ElasticsearchConnection(config: ConnectionConfig(
            driver: .elasticsearch, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))
        await #expect {
            _ = try await within { try await connection.definition(of: "things") }
        } throws: { error in
            if case DataSourceError.notAllowed = error { true } else { false }
        }
    }
}
