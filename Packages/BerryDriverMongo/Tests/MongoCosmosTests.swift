import BerryDataSourceKit
import BerryDriverKit
import Foundation
import Network
import Testing

@testable import BerryDriverMongo

/// A server that behaves like Azure Cosmos DB for MongoDB (request units)
/// where that differs from `mongod`. Known from the service: the refusal of
/// `hello` before the sign-in, as version 7.0 words it, and the commands it
/// lacks
/// (https://learn.microsoft.com/en-us/azure/cosmos-db/mongodb/feature-support-70).
/// The form of its other replies is assumed to be that of MongoDB.
private final class CosmosLikeServer: @unchecked Sendable {
    static let account = "example-account"
    static let key = "q83vEjRW/7q+ze8SNFZ4kA=="

    private let mechanism: MongoAuthMechanism
    private let listsMechanisms: Bool
    private let lock = NSLock()
    private var isSignedIn = false
    private var expected: SCRAM.ClientFinal?

    init(mechanism: MongoAuthMechanism, listsMechanisms: Bool) {
        self.mechanism = mechanism
        self.listsMechanisms = listsMechanisms
    }

    func answer(_ command: BerryDocument) throws -> BerryDocument {
        lock.lock()
        defer { lock.unlock() }
        guard case .object(let fields) = command, let name = fields.first?.0 else {
            return refusal("No command", code: 59)
        }
        switch name {
        case "isMaster": return handshake()
        case "saslStart": return try startSignIn(command)
        case "saslContinue": return endSignIn(command)
        default: break
        }
        guard isSignedIn else {
            return refusal("Command \(name.capitalized) not supported prior to authentication", code: 13)
        }
        switch name {
        case "hello":
            return handshake()
        case "buildInfo":
            return okReply([("version", .string("7.0.0"))])
        case "listCollections":
            return cursor(0, "firstBatch", [.object([("name", .string("orders")), ("type", .string("collection"))])])
        case "find":
            return cursor(42, "firstBatch", [.object([("_id", .int(1))])])
        case "getMore":
            return cursor(0, "nextBatch", [.object([("_id", .int(2))])])
        case "aggregate":
            return refusal("Unrecognized pipeline stage name: $currentOp", code: 40324)
        default:
            return refusal("Command \(name) not supported", code: 115)
        }
    }

    private func refusal(_ message: String, code: Int64) -> BerryDocument {
        .object([("ok", .double(0)), ("errmsg", .string(message)), ("code", .int(code))])
    }

    private func cursor(_ id: Int64, _ batch: String, _ documents: [BerryDocument]) -> BerryDocument {
        okReply([("cursor", .object([("id", .int(id)), (batch, .array(documents))]))])
    }

    private func handshake() -> BerryDocument {
        var fields: [(String, BerryDocument)] = [
            ("ismaster", .bool(true)), ("setName", .string("globaldb")), ("maxWireVersion", .int(21)),
        ]
        if listsMechanisms { fields.append(("saslSupportedMechs", .array([.string(mechanism.rawValue)]))) }
        return okReply(fields)
    }

    /// The server's half of the conversation, from the client's own
    /// arithmetic, which `SCRAMTests` holds against published conversations.
    private func startSignIn(_ command: BerryDocument) throws -> BerryDocument {
        let sent = text(command["payload"])
        guard command["mechanism"] == .string(mechanism.rawValue), command["$db"] == .string("admin"),
              let nonceStart = sent.range(of: ",r=")
        else { return refusal("Authentication failed.", code: 18) }
        let nonce = String(sent[nonceStart.upperBound...])
        let clientFirst = SCRAM.clientFirst(username: Self.account, nonce: nonce)
        guard clientFirst.message == sent else { return refusal("Authentication failed.", code: 18) }
        let message = "r=\(nonce)server,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096"
        let password = try SCRAM.preparedPassword(Self.key, username: Self.account, mechanism: mechanism)
        expected = try SCRAM.clientFinal(
            password: password, clientFirst: clientFirst, serverFirst: SCRAM.parseServerFirst(message), mechanism: mechanism
        )
        return sasl(message, done: false)
    }

    private func endSignIn(_ command: BerryDocument) -> BerryDocument {
        guard let expected, text(command["payload"]) == expected.message else {
            return refusal("Authentication failed.", code: 18)
        }
        isSignedIn = true
        return sasl("v=\(expected.serverSignatureExpected.base64EncodedString())", done: true)
    }

    private func sasl(_ payload: String, done: Bool) -> BerryDocument {
        okReply([("conversationId", .int(1)), ("payload", .binary(Data(payload.utf8))), ("done", .bool(done))])
    }

    private func text(_ field: BerryDocument?) -> String {
        guard case .binary(let data)? = field else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

@Suite("MongoDB driver against a server like Azure Cosmos DB")
struct MongoCosmosTests {
    /// What the form makes of the connection string of the Azure portal, see
    /// `parsesCosmosStyleConnectionString`.
    private func config(key: String = CosmosLikeServer.key) -> ConnectionConfig {
        ConnectionConfig(
            driver: .mongodb, name: "test", host: "example-account.mongo.cosmos.example", port: 10255,
            username: CosmosLikeServer.account, password: key, tlsMode: .require,
            mongoReplicaSet: "globaldb", mongoAppName: "@example-account@", mongoAuthDatabase: "admin"
        )
    }

    private func transport(
        mechanism: MongoAuthMechanism = .scramSHA256, listsMechanisms: Bool = true
    ) -> MongoStubTransport {
        let server = CosmosLikeServer(mechanism: mechanism, listsMechanisms: listsMechanisms)
        return MongoStubTransport(handlers: [{ command in try server.answer(command) }])
    }

    private func openConnection() async throws -> MongoConnection {
        let connection = try MongoConnection(config: config(), transport: transport())
        try await connection.open()
        return connection
    }

    private func documents(_ stream: AsyncThrowingStream<DataSourceEvent, Error>) async throws -> [BerryDocument] {
        var all: [BerryDocument] = []
        for try await event in stream {
            if case .items(let batch) = event { all += batch }
        }
        return all
    }

    /// The server of the test does what the test needs it for.
    @Test func helloIsRefusedBeforeTheSignIn() throws {
        let server = CosmosLikeServer(mechanism: .scramSHA256, listsMechanisms: true)
        let reply = try server.answer(.object([("hello", .int(1))]))
        #expect(MongoWireClient.refusal(in: reply) == "Command Hello not supported prior to authentication")
    }

    /// The mechanism the server takes, and whether its first reply names it.
    static let signIns: [(MongoAuthMechanism, Bool)] = [(.scramSHA256, true), (.scramSHA1, true), (.scramSHA1, false)]

    /// A server that lists no mechanisms is signed in to with SCRAM-SHA-1.
    @Test(arguments: MongoCosmosTests.signIns)
    func signsInWithTheAccountKey(mechanism: MongoAuthMechanism, listsMechanisms: Bool) async throws {
        let wire = transport(mechanism: mechanism, listsMechanisms: listsMechanisms)
        let connection = try MongoConnection(config: config(), transport: wire)
        try await connection.open()

        let commands = wire.sentCommands
        try #require(commands.count == 3)
        #expect(commands[0]["isMaster"] == .int(1))
        #expect(commands[0]["client"]?["application"]?["name"] == .string("@example-account@"))
        #expect(commands[0]["saslSupportedMechs"] == .string("admin.example-account"))
        #expect(commands[1]["mechanism"] == .string(mechanism.rawValue))
        #expect(commands[2]["saslContinue"] == .int(1))
    }

    @Test func aWrongKeyIsReportedAsARefusedSignIn() async throws {
        let connection = try MongoConnection(config: config(key: "AAAA/+=="), transport: transport())
        let error = await #expect(throws: DataSourceError.self) { try await connection.open() }
        let message = error?.localizedDescription ?? ""
        #expect(message.contains("Authentication failed."))
        #expect(!message.contains("AAAA"))
    }

    @Test func readsCollectionsDocumentsAndTheVersion() async throws {
        let connection = try await openConnection()
        let collections = try await connection.listCollections()
        #expect(collections.map(\.name) == ["orders"])
        let version = try await connection.serverVersion()
        #expect(version == "7.0.0")
        let query = DataSourceQuery.mongoFind(collection: "orders", filter: .object([]), projection: nil, limit: nil)
        let found = try await documents(connection.query(query))
        let expected: [BerryDocument] = [.object([("_id", .int(1))]), .object([("_id", .int(2))])]
        #expect(found == expected)
    }

    /// Each refusal reaches the caller in the server's words, and the
    /// connection goes on.
    @Test func aCommandTheServerLacksFailsAlone() async throws {
        let connection = try await openConnection()
        let rename = await #expect(throws: DataSourceError.self) {
            _ = try await connection.write(.renameCollection(collection: "orders", newName: "sales"))
        }
        #expect(rename?.localizedDescription.contains("Command renameCollection not supported") == true)
        let activity = await #expect(throws: DriverError.self) {
            _ = try await connection.operations(ownConnections: [:], knownAccess: nil)
        }
        #expect(activity?.localizedDescription.contains("$currentOp") == true)
        let collections = try await connection.listCollections()
        #expect(collections.count == 1)
    }

    /// The connection test and the monitors take a failed ping for a lost
    /// connection.
    @Test func aServerWithoutPingCountsAsReachable() async throws {
        let connection = try await openConnection()
        let isReachable = await connection.ping()
        #expect(isReachable)
    }

    @Test func anotherRefusalOfPingDoesNot() async throws {
        // ShutdownInProgress.
        let shutdown: MongoStubTransport.Handler = { _ in
            .object([("ok", .double(0)), ("errmsg", .string("shutting down")), ("code", .int(91))])
        }
        let plain = ConnectionConfig(driver: .mongodb, name: "test", host: "stub-host", port: 27017)
        let connection = try MongoConnection(config: plain, transport: MongoStubTransport(handlers: [helloHandler, shutdown]))
        try await connection.open()
        let isReachable = await connection.ping()
        #expect(!isReachable)
    }

    /// The service closes a connection that is idle for four minutes.
    @Test(arguments: [true, false])
    func anIdleSocketIsKeptAlive(useTLS: Bool) throws {
        let parameters = MongoSocketTransport.parameters(useTLS: useTLS, serverName: nil, trust: nil)
        let tcp = try #require(parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)
        #expect(tcp.enableKeepalive)
        #expect(tcp.keepaliveIdle + tcp.keepaliveInterval < 240)
        let hasTLS = !parameters.defaultProtocolStack.applicationProtocols.isEmpty
        #expect(hasTLS == useTLS)
    }
}
