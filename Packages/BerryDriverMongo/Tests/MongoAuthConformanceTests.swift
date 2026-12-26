import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMongo

/// Signs in to each server of `TestServer.mongoFamily` with users limited to
/// one mechanism, following the test plan of the authentication
/// specification
/// (https://github.com/mongodb/specifications/blob/master/source/auth/auth.md#test-plan).
/// The user of the compose file has both mechanisms, so the other suites
/// never sign in with SCRAM-SHA-1.
@Suite("Mongo sign-in mechanisms", .enabled(if: !TestServer.mongoFamily.isEmpty))
struct MongoAuthConformanceTests {
    private static let password = "correct horse/battery"

    private func config(
        _ server: TestServer, username: String?, password: String? = Self.password, mechanism: MongoAuthMechanism? = nil
    ) -> ConnectionConfig {
        ConnectionConfig(
            driver: .mongodb, name: server.label, host: server.host, port: server.port,
            username: username, password: password, database: server.database, tlsMode: .disable,
            mongoAuthMechanism: mechanism?.rawValue
        )
    }

    /// Runs `body` with a user that has the credentials of `mechanisms`
    /// only, and drops the user afterwards.
    private func withUser(
        _ server: TestServer, name: String? = nil, password: String = Self.password, mechanisms: [MongoAuthMechanism],
        _ body: (String) async throws -> Void
    ) async throws {
        let name = name ?? "berry_auth_\(UUID().uuidString.prefix(8))"
        let database = server.database ?? "admin"
        let root = try MongoWireClient(config: config(server, username: server.username, password: server.password))
        try await root.connect()
        do {
            _ = try await root.runCommand(.object([
                ("createUser", .string(name)), ("pwd", .string(password)),
                ("roles", .array([.string("readWrite")])),
                ("mechanisms", .array(mechanisms.map { .string($0.rawValue) })),
            ]), database: database)
            try await body(name)
        } catch {
            try? await root.dropUser(database: database, username: name)
            await root.close()
            throw error
        }
        try await root.dropUser(database: database, username: name)
        await root.close()
    }

    /// Signs in and runs `dbStats`, which the server refuses to a
    /// connection that is not signed in.
    private func signIn(_ config: ConnectionConfig) async throws {
        let client = try MongoWireClient(config: config)
        do {
            try await client.connect()
            _ = try await client.runCommand(.object([("dbStats", .int(1))]), database: config.database ?? "admin")
        } catch {
            await client.close()
            throw error
        }
        await client.close()
    }

    @Test(arguments: TestServer.mongoFamily, MongoAuthMechanism.allCases)
    func aUserWithOneMechanismSignsInAutomaticallyAndWithItNamed(
        server: TestServer, mechanism: MongoAuthMechanism
    ) async throws {
        try await withUser(server, mechanisms: [mechanism]) { name in
            try await signIn(config(server, username: name))
            try await signIn(config(server, username: name, mechanism: mechanism))
        }
    }

    /// The mechanism named is the only one tried, also when the server
    /// would accept the user with the other.
    @Test(arguments: TestServer.mongoFamily, MongoAuthMechanism.allCases)
    func namingTheMechanismAUserLacksFails(server: TestServer, mechanism: MongoAuthMechanism) async throws {
        let other = try #require(MongoAuthMechanism.allCases.first { $0 != mechanism })
        try await withUser(server, mechanisms: [mechanism]) { name in
            let error = await #expect(throws: DataSourceError.self) {
                try await signIn(config(server, username: name, mechanism: other))
            }
            #expect(error?.localizedDescription.contains(Self.password) == false)
        }
    }

    /// The old password is refused, and the user does not gain the mechanism
    /// it was made without.
    @Test(arguments: TestServer.mongoFamily)
    func aChangedPasswordReplacesTheOldOne(server: TestServer) async throws {
        try await withUser(server, mechanisms: [.scramSHA256]) { name in
            let new = "new " + Self.password, database = server.database ?? "admin"
            let root = try MongoWireClient(config: config(server, username: server.username, password: server.password))
            try await root.connect()
            do {
                try await root.changePassword(database: database, username: name, password: new)
                await root.close()
            } catch {
                await root.close()
                throw error
            }
            try await signIn(config(server, username: name, password: new))
            for refused in [config(server, username: name), config(server, username: name, password: new, mechanism: .scramSHA1)] {
                await #expect(throws: DataSourceError.self) { try await signIn(refused) }
            }
        }
    }

    @Test(arguments: TestServer.mongoFamily)
    func aUserWithBothMechanismsNegotiatesScramSha256(server: TestServer) async throws {
        try await withUser(server, mechanisms: MongoAuthMechanism.allCases) { name in
            for mechanism in MongoAuthMechanism.allCases {
                try await signIn(config(server, username: name, mechanism: mechanism))
            }
            let client = try MongoWireClient(config: config(server, username: server.username, password: server.password))
            try await client.connect()
            let credentials = MongoCredentials(username: name, authDatabase: server.database ?? "admin", mechanism: nil)
            let reply = MongoHelloResponse(try await client.runCommand(
                .object([("hello", .int(1)), ("saslSupportedMechs", .string("\(credentials.authDatabase).\(name)"))]),
                database: "admin"
            ))
            await client.close()
            #expect(Set(reply.saslSupportedMechs ?? []) == ["SCRAM-SHA-1", "SCRAM-SHA-256"])
            #expect(MongoHandshake.mechanism(for: credentials, reply: reply) == .scramSHA256)
        }
    }

    // MARK: - Authentication database

    private func open(
        _ server: TestServer, as name: String? = nil, database: String, authDatabase: String?
    ) async throws -> MongoConnection {
        let connection = try MongoConnection(config: ConnectionConfig(
            driver: .mongodb, name: server.label, host: server.host, port: server.port,
            username: name ?? server.username, password: name == nil ? server.password : Self.password,
            database: database, tlsMode: .disable, mongoAuthDatabase: authDatabase
        ))
        try await connection.open()
        return connection
    }

    /// Runs `body` with a user that may read and write `database` and is
    /// kept in `accounts`.
    private func withUser(
        _ server: TestServer, keptIn accounts: String, for database: String, _ body: (String) async throws -> Void
    ) async throws {
        let name = "berry_auth_\(UUID().uuidString.prefix(8))"
        let root = try MongoWireClient(config: config(server, username: server.username, password: server.password))
        try await root.connect()
        try await root.createUser(
            database: accounts, username: name, password: Self.password, roles: ["readWrite"], roleDatabase: database
        )
        let outcome: Result<Void, any Error>
        do {
            outcome = .success(try await body(name))
        } catch {
            outcome = .failure(error)
        }
        try? await root.dropUser(database: accounts, username: name)
        _ = try? await root.runCommand(.object([("dropDatabase", .int(1))]), database: database)
        await root.close()
        try outcome.get()
    }

    @Test(arguments: TestServer.mongoFamily)
    func aUserKeptInAdminWorksInAnotherDatabase(server: TestServer) async throws {
        let shop = "berry_shop_\(UUID().uuidString.prefix(8))"
        try await withUser(server, keptIn: "admin", for: shop) { name in
            let connection = try await open(server, as: name, database: shop, authDatabase: "admin")
            let written = try await connection.write(.insert(collection: "orders", document: .object([("_id", .int(1))])))
            #expect(written.affectedCount == 1)
            #expect(try await connection.listCollections().map(\.name) == ["orders"])
            await connection.close()

            // The refusal says where the user was looked for.
            let error = await #expect(throws: DataSourceError.self) {
                try await open(server, as: name, database: shop, authDatabase: nil).close()
            }
            let message = try #require(error?.localizedDescription)
            #expect(message.contains("“\(shop)”") && message.contains("Authentication failed"))
            #expect(!message.contains(Self.password))
        }
    }

    @Test(arguments: TestServer.mongoFamily)
    func aUserKeptInTheWorkingDatabaseNeedsNoOther(server: TestServer) async throws {
        let shop = "berry_shop_\(UUID().uuidString.prefix(8))"
        try await withUser(server, keptIn: shop, for: shop) { name in
            for authDatabase in [nil, shop] as [String?] {
                let connection = try await open(server, as: name, database: shop, authDatabase: authDatabase)
                #expect(try await connection.listCollections().isEmpty)
                await connection.close()
            }
            let error = await #expect(throws: DataSourceError.self) {
                try await open(server, as: name, database: shop, authDatabase: "admin").close()
            }
            #expect(error?.localizedDescription.contains("“admin”") == true)
        }
    }

    /// The account the app creates is kept where the connection signs in,
    /// and its role is for the working database.
    @Test(arguments: TestServer.mongoFamily)
    func aUserCreatedThroughTheConnectionSignsInTheSameWay(server: TestServer) async throws {
        let shop = "berry_shop_\(UUID().uuidString.prefix(8))"
        let name = "berry_auth_\(UUID().uuidString.prefix(8))"
        let owner = try await open(server, database: shop, authDatabase: "admin")
        try await owner.createUser(username: name, password: Self.password, roles: ["read"])
        do {
            let users = try await owner.listUsers()
            #expect(users.first { $0.username == name }?.roles == ["read"])
            #expect(users.first { $0.username == server.username }?.roles == ["root@admin"])
            let reader = try await open(server, as: name, database: shop, authDatabase: "admin")
            #expect(try await reader.listCollections().isEmpty)
            await reader.close()
        } catch {
            Issue.record(error)
        }
        try await owner.dropUser(username: name)
        #expect(try await owner.listUsers().contains { $0.username == name } == false)
        await owner.close()
    }

    /// An unknown user fails like a wrong password: neither shows up as a
    /// failed handshake or as a server that could not be found.
    @Test(arguments: TestServer.mongoFamily)
    func anUnknownUserFailsLikeAWrongPassword(server: TestServer) async throws {
        let wrongPassword = await #expect(throws: DataSourceError.self) {
            try await signIn(config(server, username: server.username, password: "wrong"))
        }
        let unknownUser = await #expect(throws: DataSourceError.self) {
            try await signIn(config(server, username: "berry_auth_nobody", password: "wrong"))
        }
        #expect(unknownUser?.localizedDescription == wrongPassword?.localizedDescription)
    }

    /// The server prepares a new user's password with its own SASLprep, so
    /// signing in shows that both prepare it alike: the roman numeral of the
    /// specification's test plan, a decomposed letter, a soft hyphen, and
    /// U+200B, which two tables of RFC 3454 map differently.
    @Test(arguments: TestServer.mongoFamily)
    func passwordsArePreparedAsTheServerPreparesThem(server: TestServer) async throws {
        let cases: [(stored: String, typed: [String])] = [
            ("\u{2163}", ["\u{2163}", "IV", "I\u{AD}V"]),
            ("m\u{1EAD}t kh\u{1EA9}u", ["m\u{1EAD}t kh\u{1EA9}u", "ma\u{323}\u{302}t kha\u{302}\u{309}u"]),
            ("a\u{200B}b", ["a\u{200B}b", "a b"]),
        ]
        for (stored, typed) in cases {
            try await withUser(server, password: stored, mechanisms: [.scramSHA256]) { name in
                for password in typed {
                    await #expect(throws: Never.self, "\(stored.debugDescription) typed as \(password.debugDescription)") {
                        try await signIn(config(server, username: name, password: password))
                    }
                }
            }
        }
        // The user name is not prepared: U+2168 and "IX" are two users.
        let suffix = UUID().uuidString.prefix(8)
        try await withUser(server, name: "\u{2168}\(suffix)", mechanisms: [.scramSHA256]) { name in
            try await signIn(config(server, username: name))
            await #expect(throws: DataSourceError.self) { try await signIn(config(server, username: "IX\(suffix)")) }
        }
    }

    /// The server applies the same rules when it creates a user, so no
    /// SCRAM-SHA-256 password exists that the client refuses to prepare.
    @Test(arguments: TestServer.mongoFamily)
    func theServerRefusesThePasswordsSASLprepRefuses(server: TestServer) async throws {
        for password in ["a\u{1F600}", "a\u{7}b", "\u{627}1"] {
            #expect(throws: SASLprep.PreparationError.self) { try SASLprep.prepare(password) }
            await #expect(throws: DataSourceError.self) {
                try await withUser(server, password: password, mechanisms: [.scramSHA256]) { _ in }
            }
        }
    }

    /// SCRAM-SHA-1 hashes the password as typed, so any text works.
    @Test(arguments: TestServer.mongoFamily)
    func scramSha1TakesAPasswordSASLprepRefuses(server: TestServer) async throws {
        try await withUser(server, password: "a\u{1F600}", mechanisms: [.scramSHA1]) { name in
            try await signIn(config(server, username: name, password: "a\u{1F600}"))
        }
    }

    /// The handshake's own fields as the server records them.
    @Test(arguments: TestServer.mongoFamily)
    func theServerListsTheClientMetadata(server: TestServer) async throws {
        let base = config(server, username: server.username, password: server.password)
        let client = try MongoWireClient(config: ConnectionConfig(
            driver: .mongodb, name: base.name, host: base.host, port: base.port, username: base.username,
            password: base.password, database: base.database, tlsMode: .disable, mongoAppName: "berry_auth_app"
        ))
        try await client.connect()
        let reply = try await client.runCommand(.object([("currentOp", .int(1)), ("$ownOps", .bool(true))]), database: "admin")
        await client.close()
        guard case .array(let operations)? = reply["inprog"] else {
            Issue.record("currentOp has no inprog")
            return
        }
        let own = try #require(operations.first { $0["appName"] == .string("berry_auth_app") })
        #expect(own["clientMetadata"]?["driver"]?["name"] == .string("BerryDB"))
        #expect(own["clientMetadata"]?["os"]?["type"] == .string("Darwin"))
    }
}
