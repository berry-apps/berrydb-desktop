import BerryDriverKit
import BerryDriverTestKit
import BerryTunnel
import Foundation
import Testing

@testable import BerryCore

@Suite("DynamoDB item gate")
struct DynamoDBItemGateTests {
    private static let details = DynamoDBTableDetails(
        keys: DynamoDBKeySchema(table: "orders", partitionKey: .init(name: "id", type: .string), sortKey: nil, indexes: []),
        size: nil
    )
    private static let item: DynamoDBItem = ["id": .string("a"), "secret": .number("1")]

    private func makeSession(
        _ connection: ScriptedItemConnection, _ protection: ConnectionProtection = ConnectionProtection(),
        tunnel: SSHTunnel? = nil
    ) -> Session {
        Session(
            id: UUID(), profileID: UUID(), protection: protection,
            config: ConnectionConfig(driver: .dynamodb, name: "Shop", database: "eu-west-1"), connection: connection,
            capabilities: Capabilities(), dialect: SQLiteDialect(), driverDisplayName: "DynamoDB", tunnel: tunnel,
            recordHistory: true
        )
    }

    private func delete() throws -> DynamoDBItemRequest { try DynamoDBItemChange.delete(Self.item, keys: Self.details.keys) }

    @Test func productionAsksWithExactlyWhatIsSent() async throws {
        let connection = ScriptedItemConnection(details: Self.details)
        let session = makeSession(connection, ConnectionProtection(isProduction: true))
        let prompter = RecordingPrompter(.typeExpectedName)
        let request = try DynamoDBItemChange.insert(Self.item, keys: Self.details.keys)
        let authorization = try #require(await DynamoDBItemGate.authorize([request], on: session, presenter: prompter))
        #expect(prompter.prompts.map(\.operations).first?.map(\.display) == [request.text])
        #expect(prompter.prompts.first?.level == .confirm(.writeOnProduction))
        _ = try await DynamoDBItemGate.send(request, on: session, authorization: authorization)
        #expect(await connection.requests.map(\.text) == [request.text])

        // One approval is one request.
        await #expect(throws: DriverError.self) {
            try await DynamoDBItemGate.send(request, on: session, authorization: authorization)
        }
        #expect(await connection.requests.count == 1)
    }

    @Test func anotherRequestIsNotCovered() async throws {
        let connection = ScriptedItemConnection(details: Self.details)
        let session = makeSession(connection)
        let approved = try DynamoDBItemChange.insert(Self.item, keys: Self.details.keys)
        let authorization = await DynamoDBItemGate.authorize([approved], on: session, presenter: RecordingPrompter(.typeExpectedName))
        let deletion = try delete()
        await #expect(throws: DriverError.self) {
            try await DynamoDBItemGate.send(deletion, on: session, authorization: authorization)
        }
        await #expect(throws: DriverError.self) { try await DynamoDBItemGate.send(approved, on: session) }
        #expect(await connection.requests.isEmpty)
    }

    @Test func aReadOnlyConnectionSendsNoWrite() async throws {
        let connection = ScriptedItemConnection(details: Self.details)
        let session = makeSession(connection, ConnectionProtection(isReadOnly: true))
        let prompter = RecordingPrompter(.typeExpectedName)
        let deletion = try delete()
        #expect(await DynamoDBItemGate.authorize([deletion], on: session, presenter: prompter) == nil)
        #expect(prompter.prompts.isEmpty)
        await #expect(throws: DriverError.self) { try await DynamoDBItemGate.send(deletion, on: session) }
        #expect(await connection.requests.isEmpty)
        _ = try await DynamoDBItemGate.send(DynamoDBRead(table: "orders").request(), on: session)
        #expect(await connection.requests.count == 1)
    }

    @Test func aDeletionIsAskedAboutElsewhereToo() async throws {
        let session = makeSession(ScriptedItemConnection(details: Self.details), ConnectionProtection(confirmation: .destructive))
        let prompter = RecordingPrompter(.decline)
        let deletion = try delete()
        #expect(await DynamoDBItemGate.authorize([deletion], on: session, presenter: prompter) == nil)
        #expect(prompter.prompts.first?.level == .confirm(.deleteData))
    }

    @Test func aPutWithoutAConditionCountsAsAReplacement() throws {
        let put = try DynamoDBItemRequest(.putItem, body: ["TableName": "orders", "Item": Self.item.mapValues(\.json)])
        #expect(DynamoDBItemGate.operation(of: put).effect == .dataWrite(.replace, hasTopLevelWhere: false))
        for (condition, kind) in [("attribute_not_exists(#a0)", WriteEffect.DataWriteKind.insert), ("attribute_exists(id)", .replace),
                                  ("attribute_not_exists(id) OR secret = :s", .replace)] {
            let body: [String: Any] = ["TableName": "orders", "Item": Self.item.mapValues(\.json), "ConditionExpression": condition]
            let request = try DynamoDBItemRequest(.putItem, body: body)
            #expect(DynamoDBItemGate.operation(of: request).effect == .dataWrite(kind, hasTopLevelWhere: false))
        }
        let scan = try DynamoDBRead(table: "orders").request()
        #expect(DynamoDBItemGate.operation(of: scan).effect == .read)
    }

    @Test func nothingIsSentWhileThereIsNoConnection() async throws {
        let connection = ScriptedItemConnection(details: Self.details)
        let session = makeSession(connection)
        _ = session.suspend()
        let request = try DynamoDBRead(table: "orders").request()
        let error = await #expect(throws: DriverError.self) { try await DynamoDBItemGate.send(request, on: session) }
        #expect(error?.localizedDescription == DriverError.notSent(.connectionDown).localizedDescription)
        #expect(await connection.requests.isEmpty)
    }

    /// The error of the driver says nothing about the tunnel, which is back
    /// up when it arrives.
    @Test(.timeLimit(.minutes(3)))
    func aReadWhoseErrorComesAfterTheReturnWasInterrupted() async throws {
        let knownHosts = FileManager.default.temporaryDirectory.appendingPathComponent("berry-kh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: knownHosts) }
        let server = try await LoopbackSSHServer.start()
        let tunnel = try await SSHTunnel.open(
            SSHConfig(
                host: "127.0.0.1", port: server.port,
                username: LoopbackSSHServer.username, password: LoopbackSSHServer.password, acceptsNewHostKeys: true),
            targetHost: "db.test", targetPort: 8000, knownHosts: KnownHostsStore(fileURL: knownHosts))
        let held = HeldStatement()
        let connection = ScriptedItemConnection(
            details: Self.details, answers: [.failure(DriverError.notConnected)], hold: { await held.hold("") }
        )
        let session = makeSession(connection, tunnel: tunnel)
        let request = try DynamoDBRead(table: "orders").request()
        let reading = Task { try await DynamoDBItemGate.send(request, on: session, recordHistory: false) }
        try await until { await connection.requests.count == 1 }
        _ = session.suspend()
        session.gate.resume(refusingNext: [])
        held.release()
        let error = await #expect(throws: DriverError.self) { try await reading.value }
        #expect(error?.localizedDescription == DriverError.interrupted.localizedDescription)
        await tunnel.close()
        await server.close()
    }

    @Test func requestsEnterTheHistory() async throws {
        let failure = DriverError.queryFailed(message: "ValidationException: no", code: 400)
        let connection = ScriptedItemConnection(details: Self.details)
        let session = makeSession(connection)
        let request = try DynamoDBRead(table: "orders").request()
        let recorded = try await RecordedHistory.statements(of: session, atLeast: 1) {
            _ = try await DynamoDBItemGate.send(request, on: session)
            _ = try await DynamoDBItemGate.send(request, on: session, recordHistory: false)
        }
        #expect(recorded.map(\.sql) == [request.text])
        #expect(recorded.first?.rowCount == 0)

        let refusing = makeSession(ScriptedItemConnection(details: Self.details, answers: Array(repeating: .failure(failure), count: 50)))
        let failed = try await RecordedHistory.statements(of: refusing, atLeast: 1) {
            _ = try? await DynamoDBItemGate.send(request, on: refusing)
        }
        #expect(failed.map(\.status).last == .failed)
    }

    @Test func theHistoryTellsAnOpenWriteFromAFailedOne() async throws {
        let refusal = DriverError.queryFailed(message: "ValidationException: no", code: 400)
        let cases: [(DriverError, ExecutedStatement.Status)] = [
            (.writeOutcomeUnknown, .unconfirmed), (.cancelled, .unconfirmed), (refusal, .failed),
        ]
        let request = try delete()
        for (error, status) in cases {
            let session = makeSession(ScriptedItemConnection(
                details: Self.details, answers: Array(repeating: .failure(error), count: 50)
            ))
            let recorded = try await RecordedHistory.statements(of: session, atLeast: 1) {
                let authorization = await DynamoDBItemGate.authorize(
                    [request], on: session, presenter: RecordingPrompter(.typeExpectedName)
                )
                _ = try? await DynamoDBItemGate.send(request, on: session, authorization: authorization)
            }
            #expect(recorded.last?.status == status)
            let shown: DriverError = status == .unconfirmed ? .writeOutcomeUnknown : error
            #expect(recorded.last?.errorMessage == shown.localizedDescription)
        }
    }
}
