import BerryDataSourceKit
import BerryDriverKit
import Foundation
import Testing

@testable import BerryDriverMongo

/// The first command on every socket and the sign-in mechanism chosen from
/// its reply, as the MongoDB driver specifications require:
/// https://github.com/mongodb/specifications/blob/master/source/mongodb-handshake/handshake.md
/// and https://github.com/mongodb/specifications/blob/master/source/auth/auth.md.
@Suite("MongoDB handshake and mechanism negotiation")
struct MongoHandshakeTests {
    private func config(
        username: String? = nil, password: String? = nil, database: String? = nil,
        mechanism: String? = nil, appName: String? = nil, applicationName: String? = nil
    ) -> ConnectionConfig {
        ConnectionConfig(
            driver: .mongodb, name: "test", host: "stub-host", port: 27017,
            username: username, password: password, database: database,
            mongoAuthMechanism: mechanism, mongoAppName: appName, applicationName: applicationName
        )
    }

    /// The reply to `isMaster` with the mechanisms the server lists.
    private func handshake(mechanisms: [String]?) -> MongoStubTransport.Handler {
        { _ in
            var extra: [(String, BerryDocument)] = [("ismaster", .bool(true)), ("helloOk", .bool(true))]
            if let mechanisms { extra.append(("saslSupportedMechs", .array(mechanisms.map { .string($0) }))) }
            return okReply(extra)
        }
    }

    private let refused: MongoStubTransport.Handler = { _ in
        .object([("ok", .double(0)), ("errmsg", .string("Authentication failed."))])
    }

    /// Connects with a user to a server that refuses the sign-in, and
    /// returns the commands sent.
    private func commandsOfRefusedSignIn(_ config: ConnectionConfig, mechanisms: [String]?) async throws -> [BerryDocument] {
        let transport = MongoStubTransport(handlers: [handshake(mechanisms: mechanisms), refused])
        let client = try MongoWireClient(config: config, transport: transport)
        await #expect(throws: (any Error).self) { try await client.connect() }
        return transport.sentCommands
    }

    // MARK: - The first command

    @Test func handshakeSendsLegacyHelloWithHelloOkOverOpMsg() async throws {
        // `MongoStubTransport` decodes requests with the OP_MSG decoder, so
        // a request in any other opcode fails here.
        let transport = MongoStubTransport(handlers: [handshake(mechanisms: nil)])
        try await MongoWireClient(config: config(), transport: transport).connect()
        let command = try #require(transport.sentCommands.first)
        guard case .object(let fields) = command else {
            Issue.record("the handshake is not a document")
            return
        }
        // The server reads the first field as the command's name.
        #expect(fields.first?.0 == "isMaster")
        #expect(fields.first?.1 == .int(1))
        #expect(command["hello"] == nil)
        #expect(command["helloOk"] == .bool(true))
        #expect(command["$db"] == .string("admin"))
        #expect(command["client"]?["driver"]?["name"] == .string("BerryDB"))
        #expect(command["client"]?["os"]?["type"] == .string("Darwin"))
    }

    @Test func handshakeAsksForSaslSupportedMechsOnlyWithCredentials() async throws {
        let anonymous = MongoStubTransport(handlers: [handshake(mechanisms: nil)])
        try await MongoWireClient(config: config(database: "shop"), transport: anonymous).connect()
        #expect(anonymous.sentCommands.count == 1)
        #expect(anonymous.sentCommands[0]["saslSupportedMechs"] == nil)

        let admin = try await commandsOfRefusedSignIn(config(username: "berry", password: "p"), mechanisms: [])
        #expect(admin[0]["saslSupportedMechs"] == .string("admin.berry"))

        // The name is sent as typed: U+2168 is "IX" after SASLprep, which
        // the specification rules out for user names.
        let named = try await commandsOfRefusedSignIn(
            config(username: "\u{2168}", password: "p", database: "shop"), mechanisms: []
        )
        #expect(named[0]["saslSupportedMechs"] == .string("shop.\u{2168}"))
    }

    @Test func secondaryReportedThroughLegacyFieldIsFollowedToPrimary() async throws {
        let seed = MongoStubTransport(handlers: [
            { _ in okReply([("ismaster", .bool(false)), ("setName", .string("rs")), ("primary", .string("primary:27018"))]) },
        ])
        let primary = MongoStubTransport(handlers: [
            { _ in okReply([("ismaster", .bool(true)), ("setName", .string("rs"))]) },
        ])
        let client = try MongoWireClient(
            config: config(), transport: seed, transportFactory: { _, _, _ in primary }
        )
        try await client.connect()
        #expect(seed.sentCommands.count == 1)
        // The primary's socket is new, so it gets a full handshake too.
        #expect(primary.sentCommands.count == 1)
        #expect(primary.sentCommands.first?["isMaster"] == .int(1))
        #expect(primary.sentCommands.first?["client"] != nil)
    }

    // MARK: - Which mechanism

    @Test func negotiatesScramSha1WhenServerListsOnlySha1() async throws {
        let commands = try await commandsOfRefusedSignIn(
            config(username: "berry", password: "p"), mechanisms: ["SCRAM-SHA-1"]
        )
        #expect(commands[1]["mechanism"] == .string("SCRAM-SHA-1"))
    }

    @Test func negotiatesScramSha256WhenTheServerListsBoth() async throws {
        let commands = try await commandsOfRefusedSignIn(
            config(username: "berry", password: "p"), mechanisms: ["SCRAM-SHA-1", "SCRAM-SHA-256", "MADE-UP"]
        )
        #expect(commands[1]["mechanism"] == .string("SCRAM-SHA-256"))
    }

    @Test func defaultsToScramSha1WhenReplyHasNoSaslSupportedMechs() async throws {
        let commands = try await commandsOfRefusedSignIn(config(username: "berry", password: "p"), mechanisms: nil)
        #expect(commands[1]["mechanism"] == .string("SCRAM-SHA-1"))
    }

    /// A refused sign-in is not repeated with another mechanism: a server in
    /// the middle could otherwise refuse the stronger one to get the weaker.
    @Test func aRefusedSignInIsNotRetriedWithAnotherMechanism() async throws {
        let commands = try await commandsOfRefusedSignIn(
            config(username: "berry", password: "p"), mechanisms: ["SCRAM-SHA-1", "SCRAM-SHA-256"]
        )
        #expect(commands.count == 2)
    }

    /// The caller gets an error and no connection to close, so the client
    /// has to close the socket itself.
    @Test func aRefusedSignInClosesTheSocket() async throws {
        let transport = MongoStubTransport(handlers: [handshake(mechanisms: ["SCRAM-SHA-256"]), refused])
        let client = try MongoWireClient(config: config(username: "berry", password: "p"), transport: transport)
        await #expect(throws: (any Error).self) { try await client.connect() }
        #expect(transport.closeCount == 1)
    }

    /// The mechanisms belong to the user as the server that signs it in
    /// knows them, so the primary's reply counts, not the seed's.
    @Test func theMechanismComesFromTheServerSignedInTo() async throws {
        let seed = MongoStubTransport(handlers: [
            { _ in
                okReply([
                    ("ismaster", .bool(false)), ("primary", .string("primary:27018")),
                    ("saslSupportedMechs", .array([.string("SCRAM-SHA-1")])),
                ])
            },
        ])
        let primary = MongoStubTransport(handlers: [handshake(mechanisms: ["SCRAM-SHA-256"]), refused])
        let client = try MongoWireClient(
            config: config(username: "berry", password: "p"), transport: seed,
            transportFactory: { _, _, _ in primary }
        )
        await #expect(throws: (any Error).self) { try await client.connect() }
        #expect(seed.sentCommands.count == 1)
        #expect(primary.sentCommands.last?["mechanism"] == .string("SCRAM-SHA-256"))
    }

    @Test func saslStartAsksToSkipTheEmptyExchange() async throws {
        let commands = try await commandsOfRefusedSignIn(
            config(username: "berry", password: "p"), mechanisms: ["SCRAM-SHA-256"]
        )
        #expect(commands[1]["options"] == .object([("skipEmptyExchange", .bool(true))]))
    }

    @Test(arguments: MongoAuthMechanism.allCases)
    func explicitAuthMechanismOverridesNegotiation(mechanism: MongoAuthMechanism) async throws {
        let other = try #require(MongoAuthMechanism.allCases.first { $0 != mechanism })
        let commands = try await commandsOfRefusedSignIn(
            config(username: "berry", password: "p", mechanism: mechanism.rawValue), mechanisms: [other.rawValue]
        )
        #expect(commands[0]["saslSupportedMechs"] == nil)
        #expect(commands[1]["mechanism"] == .string(mechanism.rawValue))
        #expect(commands.count == 2)
    }

    @Test(arguments: ["PLAIN", "MONGODB-X509", "GSSAPI", "MONGODB-AWS", "MONGODB-OIDC"])
    func rejectsUnsupportedAuthMechanismWithClearError(name: String) throws {
        let error = #expect(throws: DataSourceError.self) {
            _ = try MongoWireClient(config: config(username: "berry", password: "p", mechanism: name))
        }
        let message = error?.localizedDescription ?? ""
        #expect(message.contains(name))
        #expect(message.contains("SCRAM-SHA-256 or SCRAM-SHA-1"))
    }

    /// Text that is no mechanism fails as well, instead of being negotiated
    /// away, and is not repeated: it can be part of a mistyped password.
    @Test func anUnknownMechanismIsRefusedWithoutRepeatingIt() throws {
        for name in ["hunter2", ""] {
            let error = #expect(throws: DataSourceError.self) {
                _ = try MongoWireClient(config: config(username: "berry", password: "p", mechanism: name))
            }
            #expect(error?.localizedDescription.contains("hunter2") == false)
        }
    }

    @Test func aNamedMechanismWithoutAUserIsRefused() throws {
        #expect(throws: DataSourceError.self) {
            _ = try MongoWireClient(config: config(mechanism: "SCRAM-SHA-256"))
        }
    }

    // MARK: - Client metadata

    private func applicationName(_ config: ConnectionConfig) async throws -> BerryDocument? {
        let transport = MongoStubTransport(handlers: [handshake(mechanisms: nil)])
        try await MongoWireClient(config: config, transport: transport).connect()
        return transport.sentCommands.first?["client"]?["application"]?["name"]
    }

    /// A driver must not make up an application name, and one from the
    /// connection string is not replaced by the app's own.
    @Test func theApplicationNameIsTheConnectionStringsThenTheApps() async throws {
        #expect(try await applicationName(config()) == nil)
        #expect(try await applicationName(config(applicationName: "BerryDB monitor")) == .string("BerryDB monitor"))
        #expect(
            try await applicationName(config(appName: "@account@", applicationName: "BerryDB monitor"))
                == .string("@account@")
        )
    }

    @Test func clientMetadataStaysUnder512Bytes() throws {
        let name = String(repeating: "\u{1F600}", count: 40)
        let ordinary = MongoHandshake.clientMetadata(appName: name, driverVersion: "1.2.3")
        #expect(BSON.encode(ordinary).count <= 512)
        // 128 bytes hold 32 of these four-byte characters.
        #expect(ordinary["application"]?["name"] == .string(String(repeating: "\u{1F600}", count: 32)))
        #expect(ordinary["os"]?["name"] == .string("macOS"))
        // One byte less room: a character that does not fit is dropped whole.
        let shifted = MongoHandshake.clientMetadata(appName: "a" + name, driverVersion: "1.2.3")
        #expect(shifted["application"]?["name"] == .string("a" + String(repeating: "\u{1F600}", count: 31)))

        // The details of `os` go before anything else is shortened.
        let longVersion = String(repeating: "9", count: 250)
        let short = MongoHandshake.clientMetadata(appName: name, driverVersion: longVersion)
        #expect(BSON.encode(short).count <= 512)
        #expect(short["driver"]?["version"] == .string(longVersion))
        #expect(short["os"] == .object([("type", .string("Darwin"))]))

        let shortest = MongoHandshake.clientMetadata(appName: name, driverVersion: String(repeating: "9", count: 600))
        #expect(BSON.encode(shortest).count == 512)
        #expect(shortest["os"]?["type"] == .string("Darwin"))
    }

    // MARK: - The whole conversation

    private func text(_ field: BerryDocument?) -> String? {
        guard case .binary(let data)? = field else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private func sasl(_ payload: String, done: Bool) -> MongoStubTransport.Handler {
        { _ in
            okReply([("conversationId", .int(1)), ("payload", .binary(Data(payload.utf8))), ("done", .bool(done))])
        }
    }

    /// The SCRAM-SHA-1 conversation of the authentication specification,
    /// user "user" and password "pencil":
    /// https://github.com/mongodb/specifications/blob/master/source/auth/auth.md#scram-sha-1.
    @Test func scramSha1MatchesAuthSpecConversation() async throws {
        let transport = MongoStubTransport(handlers: [
            handshake(mechanisms: ["SCRAM-SHA-1"]),
            sasl("r=fyko+d2lbbFgONRv9qkxdawLHo+Vgk7qvUOKUwuWLIWg4l/9SraGMHEE,s=rQ9ZY3MntBeuP3E1TDVC4w==,i=10000", done: false),
            sasl("v=UMWeI25JD1yNYZRMpZ4VHvhZ9e0=", done: true),
        ])
        let client = try MongoWireClient(
            config: config(username: "user", password: "pencil"), transport: transport,
            makeNonce: { "fyko+d2lbbFgONRv9qkxdawL" }
        )
        try await client.connect()
        let commands = transport.sentCommands
        try #require(commands.count == 3)
        #expect(commands[1]["mechanism"] == .string("SCRAM-SHA-1"))
        #expect(text(commands[1]["payload"]) == "n,,n=user,r=fyko+d2lbbFgONRv9qkxdawL")
        #expect(
            text(commands[2]["payload"])
                == "c=biws,r=fyko+d2lbbFgONRv9qkxdawLHo+Vgk7qvUOKUwuWLIWg4l/9SraGMHEE,p=MC2T8BvbmWRckDw8oWl5IVghwCY="
        )
    }

    /// The same for SCRAM-SHA-256, with a server that ignores
    /// `skipEmptyExchange` and asks for one more empty round trip.
    @Test func scramSha256MatchesAuthSpecConversation() async throws {
        let transport = MongoStubTransport(handlers: [
            handshake(mechanisms: ["SCRAM-SHA-256"]),
            sasl("r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096", done: false),
            sasl("v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=", done: false),
            sasl("", done: true),
        ])
        let client = try MongoWireClient(
            config: config(username: "user", password: "pencil"), transport: transport,
            makeNonce: { "rOprNGfwEbeRWgbNEkqO" }
        )
        try await client.connect()
        let commands = transport.sentCommands
        try #require(commands.count == 4)
        #expect(text(commands[1]["payload"]) == "n,,n=user,r=rOprNGfwEbeRWgbNEkqO")
        #expect(
            text(commands[2]["payload"])
                == "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ="
        )
        #expect(text(commands[3]["payload"]) == "")
    }

    /// Nothing derived from the password leaves for a server whose first
    /// message is not acceptable, and the error does not quote it.
    @Test(arguments: [
        "r=fyko+d2lbbFgONRv9qkxdawLX,s=rQ9ZY3MntBeuP3E1TDVC4w==,i=4095",
        "r=anotherNonce,s=rQ9ZY3MntBeuP3E1TDVC4w==,i=10000",
        "r=fyko,s=rQ9ZY3MntBeuP3E1TDVC4w==,i=10000",
    ])
    func noProofIsSentAfterAnUnacceptableFirstMessage(serverFirst: String) async throws {
        let transport = MongoStubTransport(handlers: [handshake(mechanisms: nil), sasl(serverFirst, done: false)])
        let client = try MongoWireClient(
            config: config(username: "user", password: "pencil"), transport: transport,
            makeNonce: { "fyko+d2lbbFgONRv9qkxdawL" }
        )
        let error = await #expect(throws: SCRAM.SCRAMError.self) { try await client.connect() }
        #expect(transport.sentCommands.count == 2)
        #expect(error?.localizedDescription.contains("pencil") == false)
    }

    @Test func aPasswordSASLprepRefusesFailsBeforeTheSignInStarts() async throws {
        let transport = MongoStubTransport(handlers: [handshake(mechanisms: ["SCRAM-SHA-256"]), refused])
        let client = try MongoWireClient(config: config(username: "user", password: "pen\u{7}cil"), transport: transport)
        let error = await #expect(throws: SASLprep.PreparationError.self) { try await client.connect() }
        #expect(transport.sentCommands.count == 1)
        #expect(error?.localizedDescription.contains("cil") == false)
    }
}
