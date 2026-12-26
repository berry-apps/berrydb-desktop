import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverDynamoDB

@Suite("DynamoDB requests on a connection the server closes")
struct DynamoDBLostConnectionTests {
    /// A connection that has one open socket to `server`.
    private func connection(to server: LoopbackHTTPStub) async throws -> any DriverConnection {
        try await within {
            try await DynamoDBDriver().connect(ConnectionConfig(
                driver: .dynamodb, name: "test", host: "127.0.0.1", port: server.port, tlsMode: .disable,
                awsAccessKeyID: "fakeAccessKeyId", awsSecretAccessKey: "fakeSecretAccessKey", awsRegion: "us-east-1"
            ))
        }
    }

    private func run(_ sql: String, on connection: any DriverConnection) async throws {
        try await within { for try await _ in connection.execute(sql) {} }
    }

    private func statements(_ server: LoopbackHTTPStub) -> [LoopbackHTTPStub.Request] {
        server.requests.filter { $0.head.contains("ExecuteStatement") }
    }

    @Test("A SELECT is sent once more, on a new connection")
    func selectIsSentOnceMore() async throws {
        let server = try LoopbackHTTPStub.droppingReusedConnections(answering: #"{"TableNames":[],"Items":[]}"#)
        defer { server.stop() }
        let connection = try await connection(to: server)

        try await run(#"SELECT * FROM "T""#, on: connection)

        #expect(statements(server).last?.connection == 2)
    }

    /// An UPDATE can add to a number, and an INSERT that was carried out is
    /// refused the second time as a duplicate the user never made.
    @Test("A write is sent once and says that its outcome is unknown", arguments: [
        #"INSERT INTO "T" VALUE {'id':'1'}"#, #"UPDATE "T" SET n = n + 1 WHERE id = '1'"#,
    ])
    func writeIsSentOnce(sql: String) async throws {
        let server = try LoopbackHTTPStub {
            $0.head.contains("ExecuteStatement") ? .close : .answer(#"{"TableNames":[]}"#)
        }
        defer { server.stop() }
        let connection = try await connection(to: server)

        do {
            try await run(sql, on: connection)
            Issue.record("expected an error")
        } catch DriverError.connectionLost(let detail) {
            #expect(detail.contains("not known whether"))
        }
        #expect(statements(server).count == 1)
    }
}
