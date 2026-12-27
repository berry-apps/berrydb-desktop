import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverQdrant

@Suite("QdrantWire")
struct QdrantWireTests {
    @Test func pointIDPrefersStringAndObjectID() {
        #expect(QdrantWire.pointID(from: .string("abc")) as? String == "abc")
        #expect(QdrantWire.pointID(from: .objectID("507f1f77bcf86cd799439011")) as? String == "507f1f77bcf86cd799439011")
        #expect(QdrantWire.pointID(from: .int(42)) as? Int64 == 42)
    }

    /// An id is an unsigned number, and half of them do not fit `Int64`.
    @Test func aLargePointIDComesBack() {
        let id = UInt64.max - 1
        #expect(QdrantWire.pointID(from: QdrantWire.berryDocument(fromPointID: NSNumber(value: id))) as? UInt64 == id)
    }

    @Test func pointsKeepEveryKindOfVector() throws {
        let point = try #require(try JSONSerialization.jsonObject(with: Data(#"""
            {"id":1,"vector":{"image":[0.5,1],"parts":[[1,0],[0,1]],"text":{"indices":[4294967295,7],"values":[0.25,2]}}}
            """#.utf8)) as? [String: Any])
        let vector = try #require(QdrantWire.document(fromPointJSON: point)["vector"])
        #expect(vector["image"] == .vector([0.5, 1]))
        #expect(vector["parts"] == .array([.vector([1, 0]), .vector([0, 1])]))
        #expect(vector["text"]?["indices"] == .array([.int(4_294_967_295), .int(7)]))
        #expect(vector["text"]?["values"] == .vector([0.25, 2]))
        let sent = try #require(QdrantWire.vectorValue(from: vector) as? [String: Any])
        #expect(sent["image"] as? [Double] == [0.5, 1])
        #expect((sent["text"] as? [String: [Double]]) == ["indices": [4_294_967_295, 7], "values": [0.25, 2]])
        // Two rows of whole numbers would be read as a sparse vector.
        let parts = try #require(sent["parts"] as? [[Double]])
        #expect(parts.map { $0.map(Float.init) } == [[1, 0], [0, 1]])
        let json = try JSONSerialization.data(withJSONObject: parts)
        #expect(String(decoding: json, as: UTF8.self).hasPrefix("[[1.0000000000000002,0]"))
        #expect(QdrantWire.vectorValue(from: .string("x")) == nil)
    }

    @Test func aDefinitionHasTheFormOfTheRequest() throws {
        let info = try #require(try JSONSerialization.jsonObject(with: Data(#"""
            {"points_count":3,"config":{"params":{"vectors":{"image":{"size":2,"distance":"Dot"}},"shard_number":1},
             "hnsw_config":{"m":32},"optimizer_config":{"indexing_threshold":10},"quantization_config":null},
             "payload_schema":{"city":{"data_type":"keyword","points":3},
              "note":{"data_type":"text","params":{"type":"text","lowercase":true},"points":1}}}
            """#.utf8)) as? [String: Any])
        let definition = QdrantWire.definition(fromInfoJSON: info)
        #expect(Set(definition.fields.map(\.0)) == ["vectors", "shard_number", "hnsw_config", "optimizers_config", "payload_schema"])
        #expect(definition["vectors"]?["image"]?["size"] == .int(2))
        #expect(definition["optimizers_config"]?["indexing_threshold"] == .int(10))
        #expect(definition["payload_schema"]?["city"] == .string("keyword"))
        #expect(definition["payload_schema"]?["note"]?["lowercase"] == .bool(true))
    }

    @Test func shardKeysOfTheUserAreFound() {
        func definition(_ params: [String: Any]) -> BerryDocument { QdrantWire.definition(fromInfoJSON: ["config": ["params": params]]) }
        #expect(QdrantWire.hasShardKeys(definition(["sharding_method": "custom", "shard_number": 1])))
        #expect(!QdrantWire.hasShardKeys(definition(["sharding_method": "auto"])) && !QdrantWire.hasShardKeys(definition([:])))
    }

    /// An alias that another collection has by now stays there. Points do not
    /// say to which shard they belong, so the copy has no shard keys.
    @Test func aCollectionIsMadeWithItsFreeAliases() async throws {
        let server = try LoopbackHTTPStub { request in
            guard request.line.hasPrefix("GET /aliases") else { return .answer(#"{"result":true}"#) }
            return .answer(#"{"result":{"aliases":[{"alias_name":"live","collection_name":"newer"}]}}"#)
        }
        defer { server.stop() }
        let connection = try QdrantConnection(config: ConnectionConfig(
            driver: .qdrant, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))
        let definition = BerryDocument(jsonObject: [
            "vectors": ["size": 2, "distance": "Dot"], "sharding_method": "custom", "aliases": ["live", "old"],
        ])
        let refused = try await within { try await connection.create("docs", from: definition) }
        #expect(refused == [.shardKeysOfPoints, .aliasInUse("live", by: "newer")])
        #expect(try await within { try await connection.gaps(of: "docs", definition: definition) } == [.shardKeysOfPoints])
        let creation = try #require(server.requests.first { $0.line.hasPrefix("PUT /collections/docs") })
        #expect(!String(decoding: creation.body, as: UTF8.self).contains("sharding_method"))
        let aliases = server.requests.filter { $0.line.hasPrefix("POST /collections/aliases") }
        #expect(aliases.count == 1 && String(decoding: aliases[0].body, as: UTF8.self).contains(#""alias_name":"old""#))
    }

    /// The collection is there by then, so its points can still come.
    @Test func aliasesThatCannotBeLookedUpAreOnlyNamed() async throws {
        let server = try LoopbackHTTPStub { request in
            request.line.hasPrefix("GET /aliases") ? .answer(#"{"status":{"error":"busy"}}"#, status: 500) : .answer(#"{"result":true}"#)
        }
        defer { server.stop() }
        let connection = try QdrantConnection(config: ConnectionConfig(
            driver: .qdrant, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))
        let definition = BerryDocument(jsonObject: ["vectors": ["size": 2, "distance": "Dot"], "aliases": ["live"]])
        let refused = try await within { try await connection.create("docs", from: definition) }
        #expect(refused.map(\.name) == ["aliases"])
        #expect(!server.requests.contains { $0.line.hasPrefix("POST /collections/aliases") })
    }

    @Test func berryDocumentFromPointIDRoundTrips() {
        #expect(QdrantWire.berryDocument(fromPointID: "abc") == .string("abc"))
        #expect(QdrantWire.berryDocument(fromPointID: Int64(7)) == .int(7))
        #expect(QdrantWire.berryDocument(fromPointID: NSNumber(value: 9)) == .int(9))
    }

    @Test func vectorArrayFromVectorCase() {
        let floats: [Float] = [0.1, 0.2, 0.3]
        let doc = BerryDocument.vector(floats)
        // Widen the SAME Float values (not Double literals) — Float(0.1) does
        // not equal Double(0.1) bit-for-bit, so the expectation must go
        // through the same Float -> Double conversion the implementation uses.
        #expect(QdrantWire.vectorArray(from: doc) == floats.map(Double.init))
    }

    @Test func vectorArrayFromPlainArrayOfNumbers() {
        let doc = BerryDocument.array([.double(1.5), .int(2)])
        #expect(QdrantWire.vectorArray(from: doc) == [1.5, 2.0])
    }

    @Test func vectorArrayFromNonNumericArrayIsNil() {
        let doc = BerryDocument.array([.string("nope")])
        #expect(QdrantWire.vectorArray(from: doc) == nil)
    }

    @Test func vectorArrayFromNonArrayIsNil() {
        #expect(QdrantWire.vectorArray(from: .string("x")) == nil)
    }

    @Test func aNumberThatNoFloatHoldsKeepsItsValue() throws {
        let vector = try #require(QdrantWire.document(fromPointJSON: ["id": 1, "vector": [0.5, 1e300]])["vector"])
        #expect(vector == .array([.double(0.5), .double(1e300)]))
        #expect(QdrantWire.vectorArray(from: vector) == [0.5, 1e300])
        let infinite = BerryDocument.array([.double(0.5), .double(-.infinity)])
        #expect(QdrantWire.vectorArray(from: infinite) == nil)
        #expect(JSONSerialization.isValidJSONObject(try #require(QdrantWire.vectorValue(from: infinite))))
    }

    @Test func documentFromPointJSONBuildsExpectedShape() {
        let json: [String: Any] = [
            "id": "point-1",
            "score": 0.87,
            "payload": ["city": "Hanoi"],
            "vector": [0.1, 0.2],
        ]
        let doc = QdrantWire.document(fromPointJSON: json)
        #expect(doc["id"] == .string("point-1"))
        #expect(doc["score"] == .double(0.87))
        #expect(doc["payload"] == .object([("city", .string("Hanoi"))]))
        if case .vector(let v)? = doc["vector"] {
            #expect(v == [0.1, 0.2])
        } else {
            Issue.record("expected .vector field")
        }
    }

    @Test func documentFromPointJSONOmitsAbsentFields() {
        let doc = QdrantWire.document(fromPointJSON: ["id": 5])
        #expect(doc["id"] == .int(5))
        #expect(doc["score"] == nil)
        #expect(doc["payload"] == nil)
        #expect(doc["vector"] == nil)
    }

    @Test func typeLabelsCoverEveryCase() {
        #expect(QdrantWire.typeLabel(.null) == "null")
        #expect(QdrantWire.typeLabel(.bool(true)) == "bool")
        #expect(QdrantWire.typeLabel(.int(1)) == "int")
        #expect(QdrantWire.typeLabel(.double(1)) == "double")
        #expect(QdrantWire.typeLabel(.string("s")) == "string")
        #expect(QdrantWire.typeLabel(.binary(Data())) == "binary")
        #expect(QdrantWire.typeLabel(.objectID("x")) == "objectID")
        #expect(QdrantWire.typeLabel(.date(Date())) == "date")
        #expect(QdrantWire.typeLabel(.vector([1])) == "vector")
        #expect(QdrantWire.typeLabel(.array([])) == "array")
        #expect(QdrantWire.typeLabel(.object([])) == "object")
    }
}
