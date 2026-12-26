import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverElasticsearch

@Suite("Elasticsearch names for completion")
struct ElasticsearchNamesTests {
    private func connection(to server: LoopbackHTTPStub) throws -> ElasticsearchConnection {
        try ElasticsearchConnection(config: ConnectionConfig(
            driver: .elasticsearch, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))
    }

    @Test func indexesAliasesAndDataStreamsAreListed() async throws {
        let server = try LoopbackHTTPStub { _ in
            .answer("""
                {"indices":[{"name":"logs-1","attributes":["open"]}],"aliases":[{"name":"logs","indices":["logs-1"]}],
                "data_streams":[{"name":"metrics","backing_indices":[".ds-metrics-1"],"timestamp_field":"@timestamp"}]}
                """)
        }
        defer { server.stop() }
        let client = try connection(to: server)
        let names = try await within { try await client.searchNames() }
        #expect(names == [
            SearchName(name: "logs-1", kind: .index), SearchName(name: "logs", kind: .alias),
            SearchName(name: "metrics", kind: .dataStream),
        ])
    }

    @Test func fieldsKeepTheirPathsAndTypes() async throws {
        let server = try LoopbackHTTPStub { _ in
            .answer("""
                {"indices":["logs-1","logs-2"],"fields":{
                "_id":{"_id":{"type":"_id","metadata_field":true,"searchable":true,"aggregatable":false}},
                "host":{"object":{"type":"object","metadata_field":false,"searchable":false,"aggregatable":false}},
                "host.name":{"keyword":{"type":"keyword","metadata_field":false,"searchable":true,"aggregatable":true}},
                "items":{"nested":{"type":"nested","metadata_field":false,"searchable":false,"aggregatable":false}},
                "code":{"long":{"type":"long","indices":["logs-1"]},"keyword":{"type":"keyword","indices":["logs-2"]}}}}
                """)
        }
        defer { server.stop() }
        let client = try connection(to: server)
        let fields = try await within { try await client.fields(of: "logs-*") }
        #expect(fields == [
            SearchField(name: "code", type: "keyword, long"), SearchField(name: "host.name", type: "keyword"),
            SearchField(name: "items", type: "nested"),
        ])
        #expect(server.requests.first?.line.hasPrefix("GET /logs-*/_field_caps?fields=*&") == true)
    }
}
