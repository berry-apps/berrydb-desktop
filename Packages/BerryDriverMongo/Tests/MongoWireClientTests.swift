import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Network
import Testing

@testable import BerryDriverKit
@testable import BerryDriverMongo

@Suite("MongoWireClient — handshake, auth, command envelope")
struct MongoWireClientTests {
    private func makeConfig(
        username: String? = nil, password: String? = nil, database: String? = nil, authDatabase: String? = nil
    ) -> ConnectionConfig {
        ConnectionConfig(
            driver: .mongodb, name: "test", host: "stub-host", port: 27017, username: username, password: password,
            database: database, mongoAuthDatabase: authDatabase
        )
    }

    // MARK: - Handshake without auth

    @Test func connectWithoutUsernameOnlySendsTheHandshake() async throws {
        let transport = MongoStubTransport(handlers: [helloHandler])
        let client = try MongoWireClient(config: makeConfig(), transport: transport)
        try await client.connect()
        #expect(transport.sentCommands.count == 1)
        #expect(transport.sentCommands[0]["isMaster"] == .int(1))
    }

    @Test func everyCommandCarriesDollarDB() async throws {
        let transport = MongoStubTransport(handlers: [helloHandler])
        let client = try MongoWireClient(config: makeConfig(), transport: transport)
        try await client.connect()
        #expect(transport.sentCommands[0]["$db"] == .string("admin"))
    }

    @Test func requestIDsIncrementPerCommand() async throws {
        let transport = MongoStubTransport(handlers: [helloHandler, { _ in okReply() }])
        let client = try MongoWireClient(config: makeConfig(), transport: transport)
        try await client.connect()
        _ = try await client.runCommand(.object([("ping", .int(1))]), database: "admin")
        #expect(transport.sentCommands.count == 2)
    }

    // MARK: - SCRAM-SHA-256 handshake (full round trip through a fake server)

    private func parseClientFirstBare(_ payload: String) -> (username: String, nonce: String) {
        let bare = payload.hasPrefix("n,,") ? String(payload.dropFirst(3)) : payload
        var username = ""
        var nonce = ""
        for part in bare.split(separator: ",") {
            if part.hasPrefix("n=") { username = String(part.dropFirst(2)) }
            if part.hasPrefix("r=") { nonce = String(part.dropFirst(2)) }
        }
        return (username, nonce)
    }

    /// Builds a fake-but-self-consistent SCRAM server: it reuses `SCRAM`'s
    /// own (RFC-verified, see `SCRAMTests`) math from "the server's side" to
    /// compute the `v=` signature it hands back, rather than duplicating
    /// PBKDF2/HMAC in test code. This exercises `MongoWireClient`'s wire
    /// plumbing (saslStart/saslContinue field shapes, conversationId
    /// threading, the "done" loop) independently from the crypto itself.
    @Test func connectPerformsFullSCRAMHandshakeAgainstAFakeServer() async throws {
        let username = "berry"
        let password = "s3cret"
        let salt = Data([1, 2, 3, 4, 5, 6, 7, 8])
        let iterations = 4096
        final class Captured: @unchecked Sendable {
            var clientFirst: SCRAM.ClientFirst?
            var serverFirst: SCRAM.ServerFirst?
        }
        let captured = Captured()

        let transport = MongoStubTransport(handlers: [
            scramSHA256HelloHandler,
            { [self] request in
                guard case .binary(let payloadBytes)? = request["payload"] else {
                    Issue.record("expected binary payload on saslStart")
                    return okReply()
                }
                let (parsedUsername, clientNonce) = parseClientFirstBare(String(decoding: payloadBytes, as: UTF8.self))
                #expect(parsedUsername == username)
                captured.clientFirst = SCRAM.clientFirst(username: parsedUsername, nonce: clientNonce)
                let serverFirstMessage = "r=\(clientNonce)SERVERSUFFIX,s=\(salt.base64EncodedString()),i=\(iterations)"
                captured.serverFirst = try! SCRAM.parseServerFirst(serverFirstMessage)
                return okReply([
                    ("conversationId", .int(1)),
                    ("payload", .binary(Data(serverFirstMessage.utf8))),
                    ("done", .bool(false)),
                ])
            },
            { request in
                guard let clientFirst = captured.clientFirst, let serverFirst = captured.serverFirst else {
                    Issue.record("missing captured SCRAM state")
                    return okReply()
                }
                #expect(request["conversationId"] == .int(1))
                let expected = try! SCRAM.clientFinal(
                    password: password, clientFirst: clientFirst, serverFirst: serverFirst, mechanism: .scramSHA256
                )
                let serverFinalMessage = "v=\(expected.serverSignatureExpected.base64EncodedString())"
                return okReply([
                    ("conversationId", .int(1)),
                    ("payload", .binary(Data(serverFinalMessage.utf8))),
                    ("done", .bool(true)),
                ])
            },
        ])

        let client = try MongoWireClient(
            config: makeConfig(username: username, password: password, database: "berrydb"), transport: transport
        )
        try await client.connect() // must not throw — full handshake succeeds
        #expect(transport.sentCommands.count == 3) // hello, saslStart, saslContinue
        #expect(transport.sentCommands[1]["$db"] == .string("berrydb")) // authSource defaults to config.database
    }

    /// A stored connection has no authentication database and signs in as it
    /// did before there was one. The refusal names the database, without the
    /// password.
    @Test(arguments: [
        ("shop", nil, "shop"), ("shop", "", "shop"), (nil, nil, "admin"), ("shop", "admin", "admin"), (nil, "people", "people"),
    ] as [(String?, String?, String)])
    func signsInThroughTheAuthenticationDatabase(database: String?, authDatabase: String?, expected: String) async throws {
        let transport = MongoStubTransport(handlers: [
            scramSHA256HelloHandler,
            { _ in .object([("ok", .double(0)), ("errmsg", .string("Authentication failed."))]) },
        ])
        let client = try MongoWireClient(
            config: makeConfig(username: "berry", password: "s3cret", database: database, authDatabase: authDatabase),
            transport: transport
        )
        let error = await #expect(throws: DataSourceError.self) { try await client.connect() }
        #expect(transport.sentCommands[0]["saslSupportedMechs"] == .string("\(expected).berry"))
        #expect(transport.sentCommands[1]["$db"] == .string(expected))
        let message = try #require(error?.localizedDescription)
        #expect(message.contains("“\(expected)”") && message.contains("Authentication failed."))
        #expect(!message.contains("s3cret"))
    }

    @Test func connectThrowsWhenServerSignatureIsWrong() async throws {
        let transport = MongoStubTransport(handlers: [
            scramSHA256HelloHandler,
            { _ in
                okReply([
                    ("conversationId", .int(1)),
                    ("payload", .binary(Data("r=nonceSUFFIX,s=AQIDBA==,i=4096".utf8))),
                    ("done", .bool(false)),
                ])
            },
            { _ in
                // Bogus server signature — does not match what the client independently computed.
                okReply([
                    ("conversationId", .int(1)),
                    ("payload", .binary(Data("v=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=".utf8))),
                    ("done", .bool(true)),
                ])
            },
        ])
        let client = try MongoWireClient(
            config: makeConfig(username: "u", password: "p", database: "db"), transport: transport,
            makeNonce: { "nonce" }
        )
        let error = await #expect(throws: SCRAM.SCRAMError.self) {
            try await client.connect()
        }
        guard case .serverSignatureMismatch? = error else {
            Issue.record("expected a signature mismatch, got \(String(describing: error))")
            return
        }
    }

    // MARK: - Length of a reply

    /// Refused after the header. The stub has no more bytes than the reply,
    /// so reading as many as announced ends with "stub underflow", and that
    /// is how a length within the limit shows.
    @Test(arguments: [
        (nil, 48_000_000, false), (nil, 48_000_001, true), (nil, Int32.max, true), (1_000, 48_000_000, false),
        (50_000_000, 50_000_000, false), (50_000_000, 50_000_001, true), (Int64.max, 67_108_864, false), (Int64.max, 67_108_865, true),
    ] as [(Int64?, Int32, Bool)])
    func aReplyLongerThanAMessageCanBeIsRefused(stated: Int64?, announced: Int32, isRefused: Bool) async throws {
        var hello: [(String, BerryDocument)] = []
        if let stated { hello.append(("maxMessageSizeBytes", .int(stated))) }
        let transport = MongoStubTransport(handlers: [{ [hello] _ in okReply(hello) }, { _ in okReply() }])
        transport.announcedLength = announced
        let client = try MongoWireClient(config: makeConfig(), transport: transport)
        try await client.connect()

        let error = await #expect(throws: DataSourceError.self) {
            try await client.runCommand(.object([("ping", .int(1))]), database: "admin")
        }

        guard case .connectionLost(let reason)? = error else {
            Issue.record("expected a lost connection, got \(String(describing: error))")
            return
        }
        #expect(reason.contains("\(announced) bytes") == isRefused, "\(reason)")
        #expect(transport.closeCount == (isRefused ? 1 : 0))
    }

    // MARK: - Command failures

    @Test func runCommandThrowsOnNonOKReply() async throws {
        let transport = MongoStubTransport(handlers: [
            helloHandler,
            { _ in .object([("ok", .double(0)), ("errmsg", .string("no such collection"))]) },
        ])
        let client = try MongoWireClient(config: makeConfig(), transport: transport)
        try await client.connect()
        await #expect(throws: DataSourceError.self) {
            _ = try await client.runCommand(.object([("find", .string("x"))]), database: "test")
        }
    }

    // MARK: - Collections / find / aggregate / getMore / write command shapes

    @Test func listCollectionsParsesFirstBatchNames() async throws {
        let transport = MongoStubTransport(handlers: [
            helloHandler,
            { _ in
                okReply([
                    ("cursor", .object([
                        ("firstBatch", .array([
                            .object([("name", .string("users"))]),
                            .object([("name", .string("orders"))]),
                        ])),
                        ("id", .int(0)),
                    ])),
                ])
            },
        ])
        let client = try MongoWireClient(config: makeConfig(), transport: transport)
        try await client.connect()
        let collections = try await client.listCollections(database: "berrydb")
        #expect(collections.map(\.name) == ["users", "orders"])
        #expect(collections.allSatisfy { $0.database == "berrydb" })
    }

    @Test func findSendsFilterProjectionLimitAndParsesCursor() async throws {
        let transport = MongoStubTransport(handlers: [
            helloHandler,
            { request in
                #expect(request["find"] == .string("users"))
                #expect(request["filter"] == .object([("age", .int(30))]))
                #expect(request["projection"] == .object([("name", .int(1))]))
                #expect(request["limit"] == .int(5))
                #expect(request["batchSize"] == .int(1000))
                return okReply([
                    ("cursor", .object([
                        ("firstBatch", .array([.object([("_id", .int(1))])])),
                        ("id", .int(42)),
                    ])),
                ])
            },
        ])
        let client = try MongoWireClient(config: makeConfig(), transport: transport)
        try await client.connect()
        let page = try await client.find(
            database: "berrydb", collection: "users", filter: .object([("age", .int(30))]),
            projection: .object([("name", .int(1))]), limit: 5, batchSize: 1000
        )
        #expect(page.documents.count == 1)
        #expect(page.cursorID == 42)
    }

    @Test func aggregateSendsPipelineAndParsesFirstBatch() async throws {
        let transport = MongoStubTransport(handlers: [
            helloHandler,
            { request in
                #expect(request["aggregate"] == .string("orders"))
                #expect(request["pipeline"] == .array([.object([("$match", .object([]))])]))
                return okReply([("cursor", .object([("firstBatch", .array([])), ("id", .int(0))]))])
            },
        ])
        let client = try MongoWireClient(config: makeConfig(), transport: transport)
        try await client.connect()
        let page = try await client.aggregate(
            database: "berrydb", collection: "orders", pipeline: [.object([("$match", .object([]))])], batchSize: 1000
        )
        #expect(page.documents.isEmpty)
        #expect(page.cursorID == 0)
    }

    @Test func getMoreUsesNextBatchAndCarriesCursorID() async throws {
        let transport = MongoStubTransport(handlers: [
            helloHandler,
            { request in
                #expect(request["getMore"] == .int(42))
                #expect(request["collection"] == .string("users"))
                return okReply([
                    ("cursor", .object([("nextBatch", .array([.object([("_id", .int(2))])])), ("id", .int(0))])),
                ])
            },
        ])
        let client = try MongoWireClient(config: makeConfig(), transport: transport)
        try await client.connect()
        let page = try await client.getMore(database: "berrydb", collection: "users", cursorID: 42, batchSize: 1000)
        #expect(page.documents.count == 1)
        #expect(page.cursorID == 0)
    }

 // MARK: - Explicit collection creation

    @Test func createCollectionSendsCreateCommand() async throws {
        let transport = MongoStubTransport(handlers: [
            helloHandler,
            { request in
                #expect(request["create"] == .string("docs"))
                #expect(request["$db"] == .string("berrydb"))
                return okReply()
            },
        ])
        let client = try MongoWireClient(config: makeConfig(), transport: transport)
        try await client.connect()
        try await client.createCollection(database: "berrydb", collection: "docs")
    }

    @Test func createCollectionOnExistingNameThrows() async throws {
        let transport = MongoStubTransport(handlers: [
            helloHandler,
            { _ in .object([("ok", .double(0)), ("errmsg", .string("collection already exists"))]) },
        ])
        let client = try MongoWireClient(config: makeConfig(), transport: transport)
        try await client.connect()
        await #expect(throws: DataSourceError.self) {
            try await client.createCollection(database: "berrydb", collection: "docs")
        }
    }

    // MARK: - Write

    @Test func insertGeneratesObjectIDWhenMissing() async throws {
        let transport = MongoStubTransport(handlers: [
            helloHandler,
            { request in
                #expect(request["insert"] == .string("users"))
                guard case .array(let docs)? = request["documents"], docs.count == 1 else {
                    Issue.record("expected exactly one document")
                    return okReply([("n", .int(0))])
                }
                #expect(docs[0]["_id"] != nil)
                return okReply([("n", .int(1))])
            },
        ])
        let client = try MongoWireClient(config: makeConfig(), transport: transport)
        try await client.connect()
        let (count, insertedID) = try await client.insert(
            database: "berrydb", collection: "users", document: .object([("name", .string("Alice"))])
        )
        #expect(count == 1)
        guard case .objectID(let hex) = insertedID else {
            Issue.record("expected a generated ObjectId")
            return
        }
        #expect(hex.count == 24)
    }

    @Test func insertPreservesACallerSuppliedID() async throws {
        let transport = MongoStubTransport(handlers: [helloHandler, { _ in okReply([("n", .int(1))]) }])
        let client = try MongoWireClient(config: makeConfig(), transport: transport)
        try await client.connect()
        let (_, insertedID) = try await client.insert(
            database: "berrydb", collection: "users", document: .object([("_id", .int(7)), ("name", .string("Bob"))])
        )
        #expect(insertedID == .int(7))
    }

    /// Reading only one width would take the other for 0, the end of the
    /// results, and a find or a backup would stop after its first batch.
    @Test(arguments: [BerryDocument.int64(42), .int(42), .int(9_000_000_000)])
    func aCursorIsFollowedWhateverTheWidthOfItsID(id: BerryDocument) async throws {
        let reply: MongoStubTransport.Handler = { _ in
            okReply([("cursor", .object([("id", id), ("firstBatch", .array([]))]))])
        }
        let client = try MongoWireClient(
            config: makeConfig(), transport: MongoStubTransport(handlers: [helloHandler, reply])
        )
        try await client.connect()
        let page = try await client.find(
            database: "db", collection: "c", filter: .object([]), projection: nil, limit: nil, batchSize: 1
        )
        #expect(page.cursorID == id.integer)
    }

    /// The server answers `ok: 1` to a write command it could carry out and
    /// lists the documents it refused in `writeErrors`
    /// (https://www.mongodb.com/docs/manual/reference/command/insert/#output).
    @Test func aRefusedWriteIsAnErrorWithTheServersReason() async throws {
        let refusal: MongoStubTransport.Handler = { _ in
            okReply([
                ("n", .int(0)),
                ("writeErrors", .array([.object([
                    ("index", .int(0)), ("code", .int(121)), ("errmsg", .string("Document failed validation")),
                ])])),
            ])
        }
        let client = try MongoWireClient(
            config: makeConfig(), transport: MongoStubTransport(handlers: [helloHandler, refusal])
        )
        try await client.connect()
        let document = BerryDocument.object([("_id", .int(1))])
        let filter = BerryDocument.object([("_id", .int(1))])

        func expectRefused(_ write: () async throws -> Void) async {
            do {
                try await write()
                Issue.record("a refused write was reported as done")
            } catch {
                #expect(error.localizedDescription.contains("Document failed validation"))
            }
        }
        await expectRefused { _ = try await client.insert(database: "db", collection: "c", document: document) }
        await expectRefused {
            _ = try await client.update(database: "db", collection: "c", filter: filter, update: document, multi: false)
        }
        await expectRefused {
            _ = try await client.delete(database: "db", collection: "c", filter: filter, multi: false)
        }
    }

    /// The server applied the write but the members asked for did not
    /// confirm it, so a change of primary can undo it
    /// (https://www.mongodb.com/docs/manual/reference/write-concern/).
    @Test func aWriteThatWasNotConfirmedIsAnError() async throws {
        let unconfirmed: MongoStubTransport.Handler = { _ in
            okReply([
                ("n", .int(1)),
                ("writeConcernError", .object([
                    ("code", .int(64)), ("errmsg", .string("waiting for replication timed out")),
                ])),
            ])
        }
        let client = try MongoWireClient(
            config: makeConfig(), transport: MongoStubTransport(handlers: [helloHandler, unconfirmed])
        )
        try await client.connect()
        do {
            _ = try await client.insert(database: "db", collection: "c", document: .object([("_id", .int(1))]))
            Issue.record("a write that was not confirmed was reported as done")
        } catch {
            #expect(error.localizedDescription.contains("waiting for replication timed out"))
            #expect(error.localizedDescription.contains("applied"))
        }
    }

    @Test func updateSendsQAndUAndMultiFlag() async throws {
        let transport = MongoStubTransport(handlers: [
            helloHandler,
            { request in
                guard case .array(let updates)? = request["updates"], updates.count == 1 else {
                    Issue.record("expected exactly one update spec")
                    return okReply([("n", .int(0))])
                }
                #expect(updates[0]["q"] == .object([("_id", .int(1))]))
                #expect(updates[0]["multi"] == .bool(false))
                return okReply([("n", .int(1))])
            },
        ])
        let client = try MongoWireClient(config: makeConfig(), transport: transport)
        try await client.connect()
        let n = try await client.update(
            database: "berrydb", collection: "users", filter: .object([("_id", .int(1))]),
            update: .object([("$set", .object([("name", .string("X"))]))]), multi: false
        )
        #expect(n == 1)
    }

    @Test func deleteSendsQAndLimit() async throws {
        let transport = MongoStubTransport(handlers: [
            helloHandler,
            { request in
                guard case .array(let deletes)? = request["deletes"], deletes.count == 1 else {
                    Issue.record("expected exactly one delete spec")
                    return okReply([("n", .int(0))])
                }
                #expect(deletes[0]["limit"] == .int(0)) // multi: true -> limit 0 (unbounded)
                return okReply([("n", .int(3))])
            },
        ])
        let client = try MongoWireClient(config: makeConfig(), transport: transport)
        try await client.connect()
        let n = try await client.delete(database: "berrydb", collection: "users", filter: .object([]), multi: true)
        #expect(n == 3)
    }

 // MARK: - Replica-set v1: seeds -> primary discovery
    //
    // Field names/values (isWritablePrimary/primary/setName) verified live
    // against `docker-mongo-1` (standalone) and a containerized `mongod --replSet
    // ... --bind_ip_all` — see `MongoHelloResponseTests` for the
    // captured JSON. These tests exercise the seed-iteration/reconnect LOGIC
    // (which Docker can't: a single-node replica set is always its own
    // primary, so the real container never takes the reconnect branch — see
    // `Tests/docker/compose.yml`'s `mongo-rs` comment).

    private func makeSeedConfig(
        additionalHosts: [String] = [], replicaSet: String? = nil
    ) -> ConnectionConfig {
        ConnectionConfig(
            driver: .mongodb, name: "test", host: "seed0", port: 27017,
            additionalHosts: additionalHosts.isEmpty ? nil : additionalHosts,
            mongoReplicaSet: replicaSet
        )
    }

    private func primaryHello(setName: String? = nil, primary: String? = nil) -> MongoStubTransport.Handler {
        { _ in
            var extra: [(String, BerryDocument)] = [("isWritablePrimary", .bool(true))]
            if let setName { extra.append(("setName", .string(setName))) }
            if let primary { extra.append(("primary", .string(primary))) }
            return okReply(extra)
        }
    }

    private func secondaryHello(setName: String?, primary: String?) -> MongoStubTransport.Handler {
        { _ in
            var extra: [(String, BerryDocument)] = [("isWritablePrimary", .bool(false))]
            if let setName { extra.append(("setName", .string(setName))) }
            if let primary { extra.append(("primary", .string(primary))) }
            return okReply(extra)
        }
    }

    @Test func connectStaysOnSeedWhenItIsAlreadyThePrimary() async throws {
        let transport = MongoStubTransport(handlers: [primaryHello(setName: "berryrs", primary: "seed0:27017")])
        let client = try MongoWireClient(config: makeSeedConfig(), transport: transport)
        try await client.connect() // must not throw
        #expect(transport.sentCommands.count == 1) // just hello — no reconnect needed
    }

    /// A bare `{ok: 1}` hello (no `isWritablePrimary` at all — every
    /// pre-existing stub before this feature) must keep working exactly as
    /// before: treated as "usable", no reconnect attempted.
    @Test func connectTreatsAMissingIsWritablePrimaryFieldAsUsable() async throws {
        let transport = MongoStubTransport(handlers: [helloHandler])
        let client = try MongoWireClient(config: makeSeedConfig(), transport: transport)
        try await client.connect()
        #expect(transport.sentCommands.count == 1)
    }

    /// Records the `host:port` of every transport the client asks for beyond
    /// the first seed.
    private final class FactoryCalls: @unchecked Sendable {
        private let lock = NSLock()
        private var _addresses: [String] = []
        var addresses: [String] { lock.lock(); defer { lock.unlock() }; return _addresses }
        func record(_ host: String, _ port: Int) { lock.lock(); _addresses.append("\(host):\(port)"); lock.unlock() }
    }

    @Test func connectReconnectsToTheReportedPrimaryWhenTheSeedIsSecondary() async throws {
        let seedTransport = MongoStubTransport(handlers: [
            secondaryHello(setName: "berryrs", primary: "primary-host:27018"),
        ])
        let primaryTransport = MongoStubTransport(handlers: [
            primaryHello(setName: "berryrs", primary: "primary-host:27018"),
            { _ in okReply() }, // trailing ping below
        ])
        let calls = FactoryCalls()
        let client = try MongoWireClient(
            config: makeSeedConfig(additionalHosts: ["backup-seed:27017"], replicaSet: "berryrs"),
            transport: seedTransport,
            transportFactory: { host, port, _ in
                calls.record(host, port)
                return primaryTransport
            }
        )
        try await client.connect() // must not throw
        #expect(calls.addresses == ["primary-host:27018"])
        #expect(seedTransport.sentCommands.count == 1) // hello only, then abandoned
        #expect(primaryTransport.sentCommands.count == 1) // hello — subsequent commands go here
        _ = try await client.runCommand(.object([("ping", .int(1))]), database: "admin")
        #expect(primaryTransport.sentCommands.count == 2) // confirms the client stayed on the primary transport
    }

    @Test func connectFallsBackToTheNextSeedWhenTheFirstIsUnreachable() async throws {
        let unreachableTransport = MongoStubTransport(handlers: [helloHandler])
        unreachableTransport.connectError = DataSourceError.connectionFailed("refused")
        let secondSeedTransport = MongoStubTransport(handlers: [primaryHello(setName: "berryrs")])
        let client = try MongoWireClient(
            config: makeSeedConfig(additionalHosts: ["seed1:27017"], replicaSet: "berryrs"),
            transport: unreachableTransport,
            transportFactory: { _, _, _ in secondSeedTransport }
        )
        try await client.connect() // must not throw — falls through to seed1
        #expect(secondSeedTransport.sentCommands.count == 1)
    }

    @Test func connectThrowsWhenNoSeedIsReachable() async throws {
        let transport = MongoStubTransport(handlers: [helloHandler])
        transport.connectError = DataSourceError.connectionFailed("refused")
        let client = try MongoWireClient(config: makeSeedConfig(), transport: transport)
        await #expect(throws: (any Error).self) {
            try await client.connect()
        }
    }

    @Test func connectThrowsWhenSeedIsNotPrimaryAndNamesNoOne() async throws {
        let transport = MongoStubTransport(handlers: [secondaryHello(setName: "berryrs", primary: nil)])
        let client = try MongoWireClient(config: makeSeedConfig(replicaSet: "berryrs"), transport: transport)
        await #expect(throws: (any Error).self) {
            try await client.connect()
        }
    }

    @Test func connectThrowsWhenTheReportedPrimaryDoesNotConfirmItself() async throws {
        let seedTransport = MongoStubTransport(handlers: [secondaryHello(setName: "berryrs", primary: "flaky:27017")])
        // "flaky" itself still says it's not primary (e.g. a stale report).
        let flakyTransport = MongoStubTransport(handlers: [secondaryHello(setName: "berryrs", primary: nil)])
        let client = try MongoWireClient(
            config: makeSeedConfig(replicaSet: "berryrs"), transport: seedTransport,
            transportFactory: { _, _, _ in flakyTransport }
        )
        await #expect(throws: (any Error).self) {
            try await client.connect()
        }
    }

    /// Task scope point 6: `replicaSet=` mismatch is a real configuration
    /// error, surfaced immediately — not silently ignored or retried against
    /// another seed.
    @Test func connectThrowsImmediatelyOnReplicaSetNameMismatch() async throws {
        let transport = MongoStubTransport(handlers: [primaryHello(setName: "some-other-rs", primary: "seed0:27017")])
        let client = try MongoWireClient(
            config: makeSeedConfig(replicaSet: "berryrs"), transport: transport
        )
        await #expect(throws: (any Error).self) {
            try await client.connect()
        }
    }

    @Test func connectThrowsWhenReplicaSetIsExpectedButNodeReportsNone() async throws {
        // Standalone `mongod` (no setName at all) but the profile set replicaSet=.
        let transport = MongoStubTransport(handlers: [helloHandler2WithPrimaryTrueNoSetName])
        let client = try MongoWireClient(
            config: makeSeedConfig(replicaSet: "berryrs"), transport: transport
        )
        await #expect(throws: (any Error).self) {
            try await client.connect()
        }
    }

    // MARK: - Through an SSH tunnel

    /// The address a secondary names as primary is resolvable from the
    /// bastion, not from this machine, so dialing it would bypass the tunnel.
    @Test func connectThroughATunnelNeverDialsTheReportedPrimary() async throws {
        let seedTransport = MongoStubTransport(handlers: [
            secondaryHello(setName: "berryrs", primary: "primary-host:27018"),
        ])
        let calls = FactoryCalls()
        let client = try MongoWireClient(
            config: makeSeedConfig(replicaSet: "berryrs").replacingEndpoint(host: "127.0.0.1", port: 61_000),
            transport: seedTransport,
            transportFactory: { host, port, _ in
                calls.record(host, port)
                return MongoStubTransport(handlers: [self.primaryHello(setName: "berryrs")])
            }
        )
        let error = await #expect(throws: DataSourceError.self) {
            try await client.connect()
        }
        #expect(calls.addresses.isEmpty)
        #expect(seedTransport.sentCommands.count == 1)
        let message = error?.localizedDescription ?? ""
        #expect(message.contains("primary-host:27018"))
        #expect(message.contains("SSH tunnel"))
    }

    @Test func connectThroughATunnelToASecondaryNamingNoPrimaryFailsWithoutRetrying() async throws {
        let seedTransport = MongoStubTransport(handlers: [secondaryHello(setName: "berryrs", primary: nil)])
        let calls = FactoryCalls()
        let client = try MongoWireClient(
            config: makeSeedConfig().replacingEndpoint(host: "127.0.0.1", port: 61_000),
            transport: seedTransport,
            transportFactory: { host, port, _ in
                calls.record(host, port)
                return MongoStubTransport(handlers: [self.primaryHello()])
            }
        )
        let error = await #expect(throws: DataSourceError.self) {
            try await client.connect()
        }
        #expect(calls.addresses.isEmpty)
        #expect(error?.localizedDescription.contains("SSH tunnel") == true)
    }

    @Test func connectThroughATunnelToThePrimaryStaysOnTheTunnel() async throws {
        let seedTransport = MongoStubTransport(handlers: [primaryHello(setName: "berryrs", primary: "primary-host:27017")])
        let calls = FactoryCalls()
        let client = try MongoWireClient(
            config: makeSeedConfig().replacingEndpoint(host: "127.0.0.1", port: 61_000),
            transport: seedTransport,
            transportFactory: { host, port, _ in
                calls.record(host, port)
                return MongoStubTransport(handlers: [self.primaryHello()])
            }
        )
        try await client.connect()
        #expect(calls.addresses.isEmpty)
    }

    /// The tunnel is known from the config, not guessed from a loopback
    /// host: a direct connection to 127.0.0.1 still follows the redirect.
    @Test func connectToALoopbackSeedWithoutATunnelStillFollowsTheReportedPrimary() async throws {
        let seedTransport = MongoStubTransport(handlers: [
            secondaryHello(setName: nil, primary: "127.0.0.1:27018"),
        ])
        let calls = FactoryCalls()
        let client = try MongoWireClient(
            config: ConnectionConfig(driver: .mongodb, name: "local", host: "127.0.0.1", port: 27017),
            transport: seedTransport,
            transportFactory: { host, port, _ in
                calls.record(host, port)
                return MongoStubTransport(handlers: [self.primaryHello()])
            }
        )
        try await client.connect()
        #expect(calls.addresses == ["127.0.0.1:27018"])
    }
}

/// A standalone-shaped `hello` reply: `isWritablePrimary: true`, no `setName`
/// — used to test the `replicaSet=` mismatch case against a node that isn't
/// part of any replica set at all.
private let helloHandler2WithPrimaryTrueNoSetName: MongoStubTransport.Handler = { _ in
    okReply([("isWritablePrimary", .bool(true))])
}

@Suite("MongoWireClient TLS server name")
struct MongoWireClientTLSServerNameTests {
    @Test("Through an SSH tunnel the first seed checks the certificate against the profile's host")
    func tunneledSeedUsesProfileHost() throws {
        let config = ConnectionConfig(driver: .mongodb, name: "m", host: "mongo.example.test", port: 27017, tlsMode: .require)
            .replacingEndpoint(host: "127.0.0.1", port: 6000)
        let transport = try MongoWireClient.seedTransport(config: config, host: "127.0.0.1", port: 6000, useTLS: true)
        #expect(transport.serverName == "mongo.example.test")
    }

    /// A plain TCP listener stands in for the server and keeps the first
    /// bytes the client sends: the TLS ClientHello, whose SNI extension
    /// carries the server name in clear text (RFC 6066, section 3).
    @Test("The tunneled seed sends the profile's host as the TLS server name")
    func tunneledSeedSendsProfileHost() async throws {
        let hello = try await clientHello { port in
            let config = ConnectionConfig(driver: .mongodb, name: "m", host: "mongo.example.test", port: 27017, tlsMode: .require)
                .replacingEndpoint(host: "127.0.0.1", port: port)
            return try MongoWireClient.seedTransport(config: config, host: "127.0.0.1", port: port, useTLS: true)
        }
        #expect(hello.range(of: Data("mongo.example.test".utf8)) != nil)
    }

    private func clientHello(_ transport: (Int) throws -> MongoSocketTransport) async throws -> Data {
        let listener = try NWListener(using: .tcp, on: .any)
        defer { listener.cancel() }
        let received = AsyncStream<Data>.makeStream()
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                received.continuation.yield(data ?? Data())
                received.continuation.finish()
                connection.cancel()
            }
        }
        let ready = AsyncStream<Void>.makeStream()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.continuation.yield()
            case .failed, .cancelled: ready.continuation.finish()
            default: break
            }
        }
        listener.start(queue: .global())
        let isReady = try await within { await ready.stream.first { _ in true } != nil }
        try #require(isReady)
        let port = try #require(listener.port?.rawValue)
        let client = try transport(Int(port))
        let connecting = Task { try? await client.connect() }
        defer { connecting.cancel() }
        let hello = try #require(try await within { await received.stream.first { _ in true } })
        await client.close()
        return hello
    }

    /// A listener that accepts and never answers stands in for a server
    /// that leaves the TLS handshake unanswered.
    @Test("Connecting gives up when the TLS handshake gets no answer")
    func connectTimesOutWhenTheHandshakeIsUnanswered() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        defer { listener.cancel() }
        let accepted = AcceptedConnections()
        listener.newConnectionHandler = { connection in
            accepted.keep(connection)
            connection.start(queue: .global())
        }
        let ready = AsyncStream<Void>.makeStream()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.continuation.yield()
            case .failed, .cancelled: ready.continuation.finish()
            default: break
            }
        }
        listener.start(queue: .global())
        let isReady = try await within { await ready.stream.first { _ in true } != nil }
        try #require(isReady)
        let port = try #require(listener.port?.rawValue)

        let transport = MongoSocketTransport(
            host: "127.0.0.1", port: Int(port), useTLS: true, connectTimeout: .milliseconds(300)
        )
        let outcome = try await within {
            do {
                try await transport.connect()
                return "connected"
            } catch {
                return error.localizedDescription
            }
        }
        await transport.close()
        accepted.cancelAll()
        #expect(outcome.contains("timed out"))
    }

    /// The timeout bounds only the wait for `.ready`; a connection that got
    /// there stays usable after the limit has passed.
    @Test("A connection that is ready outlives the connect timeout")
    func readyConnectionOutlivesTheTimeout() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        defer { listener.cancel() }
        let accepted = AcceptedConnections()
        let received = AsyncStream<Data>.makeStream()
        listener.newConnectionHandler = { connection in
            accepted.keep(connection)
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16) { data, _, _, _ in
                received.continuation.yield(data ?? Data())
                received.continuation.finish()
            }
        }
        let ready = AsyncStream<Void>.makeStream()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.continuation.yield()
            case .failed, .cancelled: ready.continuation.finish()
            default: break
            }
        }
        listener.start(queue: .global())
        let isReady = try await within { await ready.stream.first { _ in true } != nil }
        try #require(isReady)
        let port = try #require(listener.port?.rawValue)

        let transport = MongoSocketTransport(
            host: "127.0.0.1", port: Int(port), useTLS: false, connectTimeout: .milliseconds(200)
        )
        try await within { try await transport.connect() }
        try await Task.sleep(nanoseconds: 600_000_000)
        try await within { try await transport.send(Data([1])) }
        let data = try await within { await received.stream.first { _ in true } }
        await transport.close()
        accepted.cancelAll()
        #expect(data == Data([1]))
    }

    @Test("A direct seed checks its own host")
    func directSeedUsesItsHost() throws {
        let config = ConnectionConfig(driver: .mongodb, name: "m", host: "mongo.example.test", port: 27017, tlsMode: .require)
        let transport = try MongoWireClient.seedTransport(config: config, host: "mongo.example.test", port: 27017, useTLS: true)
        #expect(transport.serverName == nil)
    }

    /// Connects the seed transport for `config` to a `TestTLSServer`
    /// presenting `leaf`; true when the TLS handshake is accepted.
    private func handshake(
        leaf: (certPath: String, keyPath: String),
        config: (Int) -> ConnectionConfig
    ) async throws -> Bool {
        let server = try await TestTLSServer(certPath: leaf.certPath, keyPath: leaf.keyPath)
        defer { server.stop() }
        let profile = config(server.port)
        let transport = try MongoWireClient.seedTransport(
            config: profile, host: profile.host ?? "", port: server.port, useTLS: true
        )
        let connected = try await within {
            do {
                try await transport.connect()
                return true
            } catch {
                return false
            }
        }
        await transport.close()
        return connected
    }

    @Test("Through an SSH tunnel only a certificate from the profile's CA naming its host is accepted")
    func tunneledSeedUsesCAFile() async throws {
        let ca = try TestCertificateAuthority()
        let other = try TestCertificateAuthority()
        defer { ca.remove(); other.remove() }
        func tunneled(_ mode: TLSMode) -> (Int) -> ConnectionConfig {
            { port in
                ConnectionConfig(driver: .mongodb, name: "m", host: "mongo.example.test", port: 27017, tlsMode: mode, caCertPath: ca.caPath)
                    .replacingEndpoint(host: "127.0.0.1", port: port)
            }
        }
        let leaf = try ca.issue("leaf", subjectAltName: "DNS:mongo.example.test")
        let foreign = try other.issue("leaf", subjectAltName: "DNS:mongo.example.test")
        let loopback = try ca.issue("loopback", subjectAltName: "IP:127.0.0.1")
        let misnamed = try ca.issue("misnamed", subjectAltName: "DNS:other.example.test")
        #expect(try await handshake(leaf: leaf, config: tunneled(.verifyFull)))
        #expect(try await !handshake(leaf: foreign, config: tunneled(.verifyFull)))
        #expect(try await !handshake(leaf: loopback, config: tunneled(.verifyFull)))
        #expect(try await !handshake(leaf: misnamed, config: tunneled(.verifyFull)))
        // verify-ca skips the name and nothing else.
        #expect(try await handshake(leaf: misnamed, config: tunneled(.verifyCA)))
        #expect(try await !handshake(leaf: foreign, config: tunneled(.verifyCA)))
    }

    @Test("A direct seed trusts the profile's CA file and only that")
    func directSeedUsesCAFile() async throws {
        let ca = try TestCertificateAuthority()
        let other = try TestCertificateAuthority()
        defer { ca.remove(); other.remove() }
        let direct: (Int) -> ConnectionConfig = { port in
            ConnectionConfig(driver: .mongodb, name: "m", host: "127.0.0.1", port: port, tlsMode: .verifyFull, caCertPath: ca.caPath)
        }
        #expect(try await handshake(leaf: try ca.issue("leaf", subjectAltName: "IP:127.0.0.1"), config: direct))
        #expect(try await !handshake(leaf: try other.issue("leaf", subjectAltName: "IP:127.0.0.1"), config: direct))
    }

    @Test("Every seed and a reported primary use the CA file")
    func otherSeedsUseCAFile() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let config = ConnectionConfig(
            driver: .mongodb, name: "m", host: "a.example.test", port: 27017, tlsMode: .verifyFull, caCertPath: ca.caPath
        )
        let transport = try MongoWireClient.memberTransport(config: config, host: "b.example.test", port: 27017, useTLS: true)
        let trust = try #require(transport.trust)
        #expect(trust.serverName == "b.example.test")
        #expect(trust.anchors?.count == 1)
    }
}

/// Keeps the listener's connections alive until the test ends, so the
/// client's handshake waits instead of seeing a reset.
private final class AcceptedConnections: @unchecked Sendable {
    private let lock = NSLock()
    private var connections: [NWConnection] = []

    func keep(_ connection: NWConnection) {
        lock.lock(); defer { lock.unlock() }
        connections.append(connection)
    }

    func cancelAll() {
        lock.lock(); defer { lock.unlock() }
        connections.forEach { $0.cancel() }
        connections.removeAll()
    }
}
