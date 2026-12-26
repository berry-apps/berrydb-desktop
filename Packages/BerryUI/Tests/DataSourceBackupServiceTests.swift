import BerryCore
import BerryDataSourceKit
import BerryDriverElasticsearch
import BerryDriverKit
import BerryDriverQdrant
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryUI

/// Restoring a backup bundle into a document store: what it asks first, what
/// it reports about documents that were not restored, and that a backup and
/// its restore give back the same documents.
@Suite("DataSourceBackupService restore")
struct DataSourceBackupServiceTests {
    /// A bundle with one collection, `users`, holding `lines`. The caller
    /// removes the returned directory.
    private func makeBundle(lines: [String]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("berry-restore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let manifest = DataSourceBackupService.Manifest(
            kind: "document", driver: "MongoDB", createdAt: "2026-01-01T00:00:00Z",
            collections: [.init(name: "users", vectorSize: nil, distance: nil)]
        )
        try JSONEncoder().encode(manifest).write(to: url.appendingPathComponent("manifest.json"))
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url.appendingPathComponent("users.ndjson"))
        return url
    }

    @Test func restoreReportsFailedInserts() async throws {
        let bundle = try makeBundle(lines: [
            #"{"name": "ann"}"#,
            "this is not JSON",
            #"{"reject": 1}"#,
            "",
            #"{"name": "bob"}"#,
        ])
        defer { try? FileManager.default.removeItem(at: bundle) }
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: false)

        let result = try await DataSourceBackupService.restore(session: session, from: bundle, presenter: nil)

        #expect(result.collections == 1)
        #expect(result.documents == 2)
        #expect(result.failed == 2)
        #expect(result.failures.count == 2)
        #expect(result.failures.first?.contains("users") == true)
        #expect(result.failures.first?.contains("2") == true)
        #expect(result.failures.last?.contains("3") == true)
        #expect(result.failures.last?.contains("rejected by the server") == true)
        #expect(await connection.writes.count == 2)

        let summary = DataSourceBackupService.summary(of: result)
        let clean = DataSourceBackupService.RestoreResult(collections: 1, documents: 2)
        #expect(summary != DataSourceBackupService.summary(of: clean))
        #expect(summary.hasPrefix(DataSourceBackupService.summary(of: clean)))
        for failure in result.failures { #expect(summary.contains(failure)) }
    }

    /// The new connection would take the rest, and leave a gap in the middle.
    @Test func aRestoreEndsWithTheConnectionItBeganOn() async throws {
        let bundle = try makeBundle(lines: (1...4).map { #"{"n": \#($0)}"# })
        defer { try? FileManager.default.removeItem(at: bundle) }
        let (lost, fresh) = (LosingStore(), GateTestDataSourceConnection())
        let session = DataSourceSession(
            profileID: nil, connection: lost, kind: .document, capabilities: DataSourceCapabilities(write: true),
            driverDisplayName: "MongoDB", displayName: "shop", openAnother: { fresh })
        await lost.loseConnection(of: session)

        let result = try await DataSourceBackupService.restore(session: session, from: bundle, presenter: nil)

        #expect(result.documents == 1)
        // The reason is said once, as that of the end.
        #expect(result.failed == 0)
        #expect(result.stopped != nil)
        #expect(!result.isClean)
        #expect(await fresh.writes.isEmpty)
        #expect(DataSourceBackupService.headline(of: result).components(separatedBy: "\n").count == 2)
    }

    /// A bundle that fails throughout is counted in full while only the
    /// first failures are kept.
    @Test func restoreKeepsOnlyTheFirstFailureMessages() async throws {
        let count = DataSourceBackupService.failureListLimit + 5
        let bundle = try makeBundle(lines: Array(repeating: "not JSON", count: count))
        defer { try? FileManager.default.removeItem(at: bundle) }
        let session = GateTestSessions.dataSource(GateTestDataSourceConnection(), isProduction: false)

        let result = try await DataSourceBackupService.restore(session: session, from: bundle, presenter: nil)

        #expect(result.documents == 0)
        #expect(result.failed == count)
        #expect(result.failures.count == DataSourceBackupService.failureListLimit)
    }

    /// On production the bundle is approved once, by typing the
    /// connection's name, and no document asks again.
    @Test func restoreOnProductionAsksOnceForTheConnectionName() async throws {
        let bundle = try makeBundle(lines: [#"{"name": "ann"}"#, #"{"name": "bob"}"#])
        defer { try? FileManager.default.removeItem(at: bundle) }
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let prompter = GateTestPrompter(.approve)

        let result = try await DataSourceBackupService.restore(session: session, from: bundle, presenter: prompter)

        #expect(result.documents == 2)
        #expect(result.failed == 0)
        #expect(prompter.levels == [
            .typedConfirm(
                objectName: GateTestSessions.connectionName,
                reason: .scriptOnProduction(name: bundle.lastPathComponent)
            ),
        ])
        #expect(await connection.createdCollections == ["users"])
        #expect(await connection.writes.count == 2)
    }

    @Test func declinedRestoreOnProductionWritesNothing() async throws {
        let bundle = try makeBundle(lines: [#"{"name": "ann"}"#])
        defer { try? FileManager.default.removeItem(at: bundle) }
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)

        await #expect(throws: WriteNotApprovedError.self) {
            try await DataSourceBackupService.restore(
                session: session, from: bundle, presenter: GateTestPrompter(.decline)
            )
        }
        #expect(await connection.createdCollections.isEmpty)
        #expect(await connection.writes.isEmpty)
    }

    // MARK: - A backup and its restore

    private func roundTrip(
        _ documents: [BerryDocument], kind: DataSourceKind = .document, schema: [String: String] = [:]
    ) async throws -> BundleTestConnection {
        let bundle = FileManager.default.temporaryDirectory
            .appendingPathComponent("berry-bundle-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: bundle) }
        let source = BundleTestConnection(documents: documents, schema: schema)
        try await DataSourceBackupService.backup(
            session: source.session(kind: kind), to: bundle, createdAt: "2026-01-01T00:00:00Z"
        )
        let target = BundleTestConnection(names: [])
        let result = try await DataSourceBackupService.restore(
            session: target.session(kind: kind), from: bundle, presenter: nil
        )
        #expect(result.failed == 0)
        return target
    }

    @Test func aRestoredMongoDocumentKeepsItsTypesAndTheOrderOfItsFields() async throws {
        let document = BerryDocument.object([
            ("_id", .objectID("56e1fc72e0c917e9c4714161")),
            ("zone", .string("north")),
            ("at", .date(Date(timeIntervalSince1970: 1_356_351_330.501))),
            ("photo", .binary(Data([0xFF, 0xFF]))),
            ("ratio", .double(5)),
            ("big", .int(9_000_000_000)),
            ("list", .array([.date(Date(timeIntervalSince1970: 0)), .null])),
            ("inner", .object([("z", .int(1)), ("a", .bool(true))])),
        ])
        let target = try await roundTrip([document])
        #expect(await target.inserted == [document])
    }

    /// `URL.lines` ends a line at these characters too.
    @Test(arguments: [DataSourceKind.document, .search])
    func aLineSeparatorInsideATextDoesNotSplitTheDocument(kind: DataSourceKind) async throws {
        let document = BerryDocument.object([("text", .string("a\u{2028}b\u{2029}c\u{85}d"))])
        let target = try await roundTrip([document], kind: kind)
        #expect(await target.inserted == [document])
    }

    /// The manifest as every version before format 2 decodes it.
    private struct FirstFormatManifest: Decodable {
        struct Entry: Decodable {
            var name: String
            var vectorSize: Int?
            var distance: String?
        }
        var kind: String
        var driver: String
        var createdAt: String
        var collections: [Entry]
    }

    private func manifestData(kind: DataSourceKind) async throws -> Data {
        let bundle = FileManager.default.temporaryDirectory
            .appendingPathComponent("berry-bundle-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: bundle) }
        let source = BundleTestConnection(documents: [], schema: [:])
        try await DataSourceBackupService.backup(session: source.session(kind: kind), to: bundle, createdAt: "")
        return try Data(contentsOf: bundle.appendingPathComponent("manifest.json"))
    }

    /// An older app would insert `{"$date": …}` as a document. It has to
    /// fail on the manifest, which it reads before it asks or writes.
    @Test func anOlderAppCannotReadABundleOfTypedDocuments() async throws {
        let typed = try await manifestData(kind: .document)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(FirstFormatManifest.self, from: typed) }
        for kind in [DataSourceKind.vector, .search] {
            let plain = try await manifestData(kind: kind)
            #expect(try JSONDecoder().decode(FirstFormatManifest.self, from: plain).collections.map(\.name) == ["things"])
        }
    }

    /// In a bundle of the first format `$date` is a field like any other.
    @Test func aBundleOfTheFirstFormatIsReadAsPlainJSON() async throws {
        let bundle = try makeBundle(lines: [#"{"at": {"$date": "x"}}"#])
        defer { try? FileManager.default.removeItem(at: bundle) }
        let target = BundleTestConnection()
        try await DataSourceBackupService.restore(session: target.session(kind: .document), from: bundle, presenter: nil)
        #expect(await target.inserted == [.object([("at", .object([("$date", .string("x"))]))])])
    }

    @Test(arguments: [
        (#"{"formatVersion": 4, "somethingElse": []}"#, DataSourceBackupService.BundleError.newerFormat),
        (#"{"formatVersion": 2, "kind": "document", "driver": "MongoDB", "createdAt": "", "collections": []}"#,
         .noCollectionList),
    ]) func aBundleThisVersionCannotReadIsRefused(
        manifest: String, error: DataSourceBackupService.BundleError
    ) async throws {
        let bundle = try makeBundle(lines: [#"{"a": 1}"#])
        defer { try? FileManager.default.removeItem(at: bundle) }
        try Data(manifest.utf8).write(to: bundle.appendingPathComponent("manifest.json"))
        let target = BundleTestConnection()
        await #expect(throws: error) {
            try await DataSourceBackupService.restore(
                session: target.session(kind: .document), from: bundle, presenter: nil
            )
        }
        #expect(await target.inserted.isEmpty)
    }

    /// Refused before anything is asked or created.
    @Test func aBundleOfAnotherEngineIsRefused() async throws {
        let bundle = try makeBundle(lines: [#"{"a": 1}"#])
        defer { try? FileManager.default.removeItem(at: bundle) }
        let target = BundleTestConnection()
        let prompter = GateTestPrompter(.approve)
        await #expect(throws: DataSourceBackupService.BundleError.otherEngine(backup: "MongoDB", connection: "Test")) {
            try await DataSourceBackupService.restore(
                session: target.session(kind: .search), from: bundle, presenter: prompter
            )
        }
        #expect(prompter.prompts.isEmpty)
        #expect(await target.inserted.isEmpty)
    }

    /// Qdrant closes a connection that was idle for 5 seconds, and a restore
    /// lists a request that failed instead of ending with it.
    @Test func aRestoreKeepsAPointWhoseConnectionWasClosed() async throws {
        let server = try LoopbackHTTPStub { request in
            if request.line.hasPrefix("PUT /collections/c/points"), request.turn > 1 { return .close }
            return .answer(#"{"result":{"points":[{"id":1,"vector":[3,4],"payload":{}}]},"status":"ok"}"#)
        }
        defer { server.stop() }
        let bundle = FileManager.default.temporaryDirectory
            .appendingPathComponent("berry-bundle-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: bundle) }
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let manifest = DataSourceBackupService.Manifest(
            kind: "vector", driver: "Qdrant", createdAt: "", collections: [.init(name: "c", vectorSize: 2, distance: "Dot")]
        )
        try JSONEncoder().encode(manifest).write(to: bundle.appendingPathComponent("manifest.json"))
        try Data(#"{"id":1,"vector":[3,4]}"#.utf8).write(to: bundle.appendingPathComponent("c.ndjson"))

        let restored = try await within {
            let connection = try await QdrantDriver().connect(ConnectionConfig(
                driver: .qdrant, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
            ))
            let session = GateTestSessions.dataSource(connection, isProduction: false, kind: .vector)
            return try await DataSourceBackupService.restore(session: session, from: bundle, presenter: nil)
        }

        #expect(restored == DataSourceBackupService.RestoreResult(collections: 1, documents: 1))
    }

    /// Elasticsearch answers 200 with the documents of the other shards when
    /// one shard fails, which ends the scroll like its last page does.
    @Test(arguments: [
        #""timed_out":false,"_shards":{"total":2,"successful":1,"failed":1,"failures":[{"shard":0,"index":"things","reason":{"type":"no_shard_available_action_exception","reason":"no copy of the shard"}}]}"#,
        #""timed_out":true,"_shards":{"total":2,"successful":2,"failed":0}"#,
    ])
    func aBackupWithMissingDocumentsFails(status: String) async throws {
        let server = try LoopbackHTTPStub { request in
            if request.line.contains("/_resolve/") { return .answer(#"{"indices":[{"name":"things"}]}"#) }
            if request.line.contains("/_pit") { return .answer(#"{"id":"p"}"#) }
            return .answer(#"{\#(status),"hits":{"hits":[{"_id":"1","_source":{"a":1},"sort":[1]}]}}"#)
        }
        defer { server.stop() }
        let bundle = FileManager.default.temporaryDirectory
            .appendingPathComponent("berry-bundle-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: bundle) }
        let connection = try await ElasticsearchDriver().connect(ConnectionConfig(
            driver: .elasticsearch, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable
        ))
        let session = GateTestSessions.dataSource(connection, isProduction: false, kind: .search)

        await #expect(throws: MissingResults.self) {
            try await within { try await DataSourceBackupService.backup(session: session, to: bundle, createdAt: "") }
        }
        #expect(!FileManager.default.fileExists(atPath: bundle.path))
    }

    /// A backup that fails leaves the bundle of the same name as it was, and
    /// one that succeeds replaces all of it.
    @Test func aBackupReplacesABundleOnlyWhenItIsComplete() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("berry-bundles-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bundle = folder.appendingPathComponent("shop", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: bundle.appendingPathComponent("manifest.json"))
        try Data("old".utf8).write(to: bundle.appendingPathComponent("gone.ndjson"))

        let failing = BundleTestConnection(documents: [.object([("a", .int(1))])], failure: .connectionLost("cut"))
        await #expect(throws: DataSourceError.self) {
            try await DataSourceBackupService.backup(session: failing.session(kind: .document), to: bundle, createdAt: "")
        }
        #expect(try String(contentsOf: bundle.appendingPathComponent("manifest.json"), encoding: .utf8) == "old")

        let source = BundleTestConnection(documents: [.object([("a", .int(1))])])
        try await DataSourceBackupService.backup(session: source.session(kind: .document), to: bundle, createdAt: "")
        #expect(try FileManager.default.contentsOfDirectory(atPath: bundle.path).sorted() == ["SHA256SUMS", "manifest.json", "things.ndjson"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["shop"])
    }

    /// Two names that differ only in case, or by a character no file name can
    /// hold, are one file on most Macs. The second collection must not
    /// replace the first one.
    @Test func collectionsWhoseNamesMakeOneFileNameAreBothKept() async throws {
        let bundle = FileManager.default.temporaryDirectory
            .appendingPathComponent("berry-bundle-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: bundle) }
        let names = ["Users", "users", "a/b", "a_b", "users-2"]
        let source = BundleTestConnection(names: names)
        try await DataSourceBackupService.backup(session: source.session(kind: .document), to: bundle, createdAt: "")
        let target = BundleTestConnection()
        try await DataSourceBackupService.restore(session: target.session(kind: .document), from: bundle, presenter: nil)
        #expect(await target.inserted == names.map { .object([("from", .string($0))]) })
        #expect(await target.insertedInto == names)
    }

    @Test func aCollectionWhoseFileIsMissingIsReported() async throws {
        let bundle = try makeBundle(lines: [#"{"a": 1}"#])
        defer { try? FileManager.default.removeItem(at: bundle) }
        try FileManager.default.removeItem(at: bundle.appendingPathComponent("users.ndjson"))
        let target = BundleTestConnection()
        let result = try await DataSourceBackupService.restore(
            session: target.session(kind: .document), from: bundle, presenter: nil
        )
        #expect(result.failed == 1)
        #expect(result.failures.first?.contains("users") == true)
    }

    @Test func aQdrantBundleRecordsTheDistanceOfTheCollection() async throws {
        let point = BerryDocument.object([("id", .int(1)), ("vector", .vector([1, 0]))])
        let target = try await roundTrip(
            [point], kind: .vector, schema: ["_vector.size": "2", "_vector.distance": "Dot"]
        )
        #expect(await target.createOptions == [.object([("vectorSize", .int(2)), ("distance", .string("Dot"))])])
    }
}

/// A store that hands out `documents` from one collection, `things`, or from
/// each collection of `names` one document that says where it is from. It
/// keeps what a restore writes.
actor BundleTestConnection: DataSourceConnection {
    struct Introspector: DataSourceIntrospector {
        let schema: [String: String]
        func collections() async throws -> [CollectionRef] { [] }
        func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { schema }
    }

    nonisolated let id = UUID()
    private nonisolated let documents: [BerryDocument]
    private nonisolated let schema: [String: String]
    private nonisolated let names: [String]
    private(set) var inserted: [BerryDocument] = []
    private(set) var insertedInto: [String] = []
    private(set) var createOptions: [BerryDocument] = []

    private nonisolated let failure: DataSourceError?

    init(documents: [BerryDocument] = [], schema: [String: String] = [:], failure: DataSourceError? = nil) {
        self.documents = documents
        self.schema = schema
        self.failure = failure
        names = ["things"]
    }

    init(names: [String]) {
        documents = []
        schema = [:]
        failure = nil
        self.names = names
    }

    nonisolated func session(kind: DataSourceKind) -> DataSourceSession {
        DataSourceSession(
            profileID: nil, isProduction: false, connection: self, kind: kind,
            capabilities: DataSourceCapabilities(write: true), driverDisplayName: "Test", displayName: "test"
        )
    }

    func listCollections() async throws -> [CollectionRef] { names.map { CollectionRef(name: $0) } }
    func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws { createOptions.append(options) }

    nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
        var documents = documents
        if names.count > 1, case .mongoFind(let collection, _, _, _) = request {
            documents = [.object([("from", .string(collection))])]
        }
        return AsyncThrowingStream { [documents] continuation in
            continuation.yield(.items(documents))
            if let failure { return continuation.finish(throwing: failure) }
            continuation.yield(.complete(DataSourceStats(itemsReturned: documents.count, duration: .zero)))
            continuation.finish()
        }
    }

    func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult {
        if case .insert(let collection, let document) = change {
            inserted.append(document)
            insertedInto.append(collection)
        }
        return DataSourceWriteResult(affectedCount: 1)
    }

    nonisolated func cancelCurrentQuery() {}
    nonisolated var introspector: any DataSourceIntrospector { Introspector(schema: schema) }
    func ping() async -> Bool { true }
    func close() async {}
}

/// Is replaced by a new connection during the second write.
private actor LosingStore: DataSourceConnection {
    private struct Introspector: DataSourceIntrospector {
        func collections() async throws -> [CollectionRef] { [] }
        func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { [:] }
    }

    nonisolated let id = UUID()
    private var written = 0
    private var session: DataSourceSession?

    func loseConnection(of session: DataSourceSession) { self.session = session }

    func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult {
        if written == 1, let session {
            session.live.suspend()
            try await session.reopen()
            throw DriverError.connectionLost("reset by peer")
        }
        written += 1
        return DataSourceWriteResult(affectedCount: 1)
    }

    func listCollections() async throws -> [CollectionRef] { [] }
    func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {}
    nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func createUser(username: String, password: String, roles: [String]) async throws {}
    func dropUser(username: String) async throws {}
    nonisolated func cancelCurrentQuery() {}
    nonisolated var introspector: any DataSourceIntrospector { Introspector() }
    func ping() async -> Bool { true }
    func close() async {}
}
