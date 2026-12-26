import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMongo

/// MongoDB's databases for the list, its own ones marked.
@Suite("Mongo databases")
struct MongoDatabasesTests {
    private func connection(answering reply: BerryDocument, database: String? = nil) async throws -> MongoConnection {
        let transport = MongoStubTransport(handlers: [
            helloHandler,
            { request in
                #expect(request["listDatabases"] != nil && request["$db"] == .string("admin"))
                return reply
            },
        ])
        let config = ConnectionConfig(driver: .mongodb, name: "test", host: "stub-host", port: 27017, database: database)
        let connection = try MongoConnection(config: config, transport: transport)
        try await connection.open()
        return connection
    }

    @Test func marksTheServersOwn() async throws {
        let entries = ["shop", "config", "admin", "archive"].map { BerryDocument.object([("name", .string($0))]) }
        let connection = try await connection(answering: okReply([("databases", .array(entries))]))

        let databases = try await connection.databases()

        #expect(databases.map(\.name) == ["admin", "archive", "config", "shop"])
        #expect(databases.filter(\.isSystem).map(\.name) == ["admin", "config"])
        #expect(connection.workingDatabase == "test")
    }

    @Test func aRefusalIsPassedOn() async throws {
        let refusal = BerryDocument.object([("ok", .int(0)), ("code", .int(13)), ("errmsg", .string("not authorized on admin"))])
        let connection = try await connection(answering: refusal, database: "shop")
        await #expect(throws: DataSourceError.self) { _ = try await connection.databases() }
    }
}
