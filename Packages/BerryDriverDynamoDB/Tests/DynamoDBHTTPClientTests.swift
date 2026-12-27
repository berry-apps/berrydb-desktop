import BerryDriverKit
import Foundation
import Testing

@testable import BerryDriverDynamoDB

@Suite("DynamoDBHTTPClient — request signing, target headers, response parsing, error mapping")
struct DynamoDBHTTPClientTests {
    private func makeClient(
        host: String, port: Int = 8000, handler: @escaping DynamoDBStubURLProtocol.Handler
    ) throws -> DynamoDBHTTPClient {
        let session = DynamoDBStubURLProtocol.session(host: host, handler: handler)
        let config = ConnectionConfig(
            driver: .dynamodb, name: "test", host: host, port: port, tlsMode: .disable,
            awsAccessKeyID: "fakeAccessKeyId", awsSecretAccessKey: "fakeSecretAccessKey", awsRegion: "us-east-1"
        )
        return try DynamoDBHTTPClient(config: config, session: HTTPDriverSession(session: session))
    }

    // MARK: Request shape

    @Test func executeStatementSendsSignedRequestWithCorrectTarget() async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let client = try makeClient(host: host) { request, body in
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "X-Amz-Target") == "DynamoDB_20120810.ExecuteStatement")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-amz-json-1.0")
            #expect(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("AWS4-HMAC-SHA256") == true)
            let json = dynamoStubBody(body)
            #expect(json["Statement"] as? String == #"SELECT * FROM "Music""#)
            return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["Items": []]))
        }
        let page = try await client.executeStatement(
            #"SELECT * FROM "Music""#, nextToken: nil, limit: nil, effect: .reads
        )
        #expect(page.items.isEmpty)
        #expect(page.nextToken == nil)
    }

    @Test func executeStatementIncludesNextTokenAndLimitWhenGiven() async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let client = try makeClient(host: host) { request, body in
            let json = dynamoStubBody(body)
            #expect(json["NextToken"] as? String == "page-2-token")
            #expect(json["Limit"] as? Int == 500)
            return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["Items": []]))
        }
        _ = try await client.executeStatement("SELECT * FROM \"T\"", nextToken: "page-2-token", limit: 500, effect: .reads)
    }

    @Test func executeStatementParsesItemsAndNextToken() async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let client = try makeClient(host: host) { request, _ in
            let body: [String: Any] = [
                "Items": [["Artist": ["S": "Acme"]]],
                "NextToken": "abc123",
            ]
            return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(body))
        }
        let page = try await client.executeStatement("SELECT * FROM \"T\"", nextToken: nil, limit: nil, effect: .reads)
        #expect(page.items.count == 1)
        #expect(page.nextToken == "abc123")
    }

    @Test func listTablesFollowsLastEvaluatedTableNamePagination() async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let callCount = Box(0)
        let client = try makeClient(host: host) { request, body in
            #expect(request.value(forHTTPHeaderField: "X-Amz-Target") == "DynamoDB_20120810.ListTables")
            callCount.mutate { $0 += 1 }
            let json = dynamoStubBody(body)
            if json["ExclusiveStartTableName"] == nil {
                return (
                    dynamoStubResponse(request.url!, status: 200),
                    dynamoStubJSON(["TableNames": ["A"], "LastEvaluatedTableName": "A"])
                )
            }
            #expect(json["ExclusiveStartTableName"] as? String == "A")
            return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["TableNames": ["B"]]))
        }
        let names = try await client.listTables()
        #expect(names == ["A", "B"])
        #expect(callCount.wrappedValue == 2)
    }

    @Test func describeTableReturnsTheTableDictionary() async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let client = try makeClient(host: host) { request, body in
            #expect(request.value(forHTTPHeaderField: "X-Amz-Target") == "DynamoDB_20120810.DescribeTable")
            #expect(dynamoStubBody(body)["TableName"] as? String == "Music")
            return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["Table": ["TableName": "Music"]]))
        }
        let table = try await client.describeTable(name: "Music")
        #expect(table["TableName"] as? String == "Music")
    }

    // MARK: Error mapping — DynamoDB's JSON-protocol error shape, verified against dynamodb-local:
    // {"__type": "com.amazonaws.dynamodb.v20120810#ResourceNotFoundException", "Message": "..."}

    @Test func mapsDynamoDBExceptionTypeAndMessage() async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let client = try makeClient(host: host) { request, _ in
            let body: [String: Any] = [
                "__type": "com.amazonaws.dynamodb.v20120810#ResourceNotFoundException",
                "Message": "Cannot do operations on a non-existent table",
            ]
            return (dynamoStubResponse(request.url!, status: 400), dynamoStubJSON(body))
        }
        do {
            _ = try await client.executeStatement("SELECT * FROM \"Ghost\"", nextToken: nil, limit: nil, effect: .reads)
            Issue.record("expected throw")
        } catch let DriverError.queryFailed(message, code, _) {
            #expect(message.contains("ResourceNotFoundException"))
            #expect(message.contains("non-existent table"))
            #expect(code == 400)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func networkFailureMapsToConnectionFailed() async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let client = try makeClient(host: host) { _, _ in throw URLError(.cannotConnectToHost) }
        do {
            _ = try await client.listTables()
            Issue.record("expected throw")
        } catch DriverError.connectionFailed {
            // expected
        } catch {
            Issue.record("expected .connectionFailed, got \(error)")
        }
    }

    @Test func cancelledRequestMapsToCancelled() async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let client = try makeClient(host: host) { _, _ in throw URLError(.cancelled) }
        do {
            _ = try await client.listTables()
            Issue.record("expected throw")
        } catch DriverError.cancelled {
            // expected
        } catch {
            Issue.record("expected .cancelled, got \(error)")
        }
    }

    // MARK: Endpoint construction

    @Test func explicitHostBuildsLocalEndpoint() throws {
        let client = try makeClient(host: "127.0.0.1", port: 18000) { request, _ in
            (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON([:]))
        }
        #expect(client.baseURL.absoluteString == "http://127.0.0.1:18000")
    }

    @Test func missingHostDerivesRealAWSEndpointFromRegion() throws {
        let config = ConnectionConfig(
            driver: .dynamodb, name: "test",
            awsAccessKeyID: "AKIDEXAMPLE", awsSecretAccessKey: "secret", awsRegion: "eu-west-1"
        )
        let client = try DynamoDBHTTPClient(config: config, session: HTTPDriverSession(session: URLSession(configuration: .ephemeral)))
        #expect(client.baseURL.absoluteString == "https://dynamodb.eu-west-1.amazonaws.com")
    }

    @Test(arguments: ["eu-west-1.example.com/", "eu.west", "eu/west", "eu west-1", "EU-WEST-1", "eu-west-1#", "eu-west-1@x", "vùng"])
    func aRegionThatIsNoneMakesNoEndpoint(region: String) throws {
        let config = ConnectionConfig(
            driver: .dynamodb, name: "test",
            awsAccessKeyID: "AKIDEXAMPLE", awsSecretAccessKey: "secret", awsRegion: region
        )
        do {
            _ = try DynamoDBHTTPClient(config: config, session: HTTPDriverSession(session: URLSession(configuration: .ephemeral)))
            Issue.record("made an endpoint of \(region)")
        } catch DriverError.connectionFailed(let message) {
            #expect(message.contains(region))
        }
    }

    @Test(arguments: ["us-gov-west-1", "cn-northwest-1", "ap-southeast-7"])
    func otherRegionsMakeTheirEndpoint(region: String) throws {
        let config = ConnectionConfig(
            driver: .dynamodb, name: "test",
            awsAccessKeyID: "AKIDEXAMPLE", awsSecretAccessKey: "secret", awsRegion: region
        )
        let client = try DynamoDBHTTPClient(config: config, session: HTTPDriverSession(session: URLSession(configuration: .ephemeral)))
        #expect(client.baseURL.host == "dynamodb.\(region).amazonaws.com")
    }

    /// dynamodb-local takes any name for a region.
    @Test func aConnectionWithAHostKeepsTheRegionItHas() throws {
        let config = ConnectionConfig(
            driver: .dynamodb, name: "test", host: "127.0.0.1", port: 8000, tlsMode: .disable,
            awsAccessKeyID: "x", awsSecretAccessKey: "x", awsRegion: "Local.Test"
        )
        let client = try DynamoDBHTTPClient(config: config, session: HTTPDriverSession(session: URLSession(configuration: .ephemeral)))
        #expect(client.baseURL.host == "127.0.0.1")
    }

    @Test func missingCredentialsThrowsConnectionFailed() {
        let config = ConnectionConfig(driver: .dynamodb, name: "test", host: "127.0.0.1", port: 8000)
        #expect(throws: DriverError.self) {
            _ = try DynamoDBHTTPClient(config: config, session: HTTPDriverSession(session: URLSession(configuration: .ephemeral)))
        }
    }

    // MARK: Host header through an SSH tunnel

    /// Sends one ListTables through a config swapped to a tunnel and returns
    /// the request the stub saw. The dialed host is unique per call because
    /// the stub routes by URL host and tests run in parallel.
    private func tunneledRequest(
        profileHost: String, profilePort: Int?, tlsMode: TLSMode
    ) async throws -> URLRequest {
        let dialed = "tunnel-\(UUID().uuidString)".lowercased()
        let profile = ConnectionConfig(
            driver: .dynamodb, name: "test", host: profileHost, port: profilePort, tlsMode: tlsMode,
            awsAccessKeyID: "fakeAccessKeyId", awsSecretAccessKey: "fakeSecretAccessKey", awsRegion: "us-east-1"
        )
        let session = DynamoDBStubURLProtocol.session(host: dialed) { request, _ in
            (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["TableNames": []]))
        }
        let client = try DynamoDBHTTPClient(
            config: profile.replacingEndpoint(host: dialed, port: 6000),
            session: HTTPDriverSession(session: session)
        )
        _ = try await client.listTables()
        return try #require(DynamoDBStubURLProtocol.requests(for: dialed).first)
    }

    @Test func tunneledRequestDialsTheTunnelButSignsAndSendsTheProfileHost() async throws {
        let request = try await tunneledRequest(profileHost: "db.example.test", profilePort: 8000, tlsMode: .disable)
        #expect(request.url?.port == 6000)
        #expect(request.url?.host?.hasPrefix("tunnel-") == true)
        #expect(request.value(forHTTPHeaderField: "Host") == "db.example.test:8000")
        let authorization = try #require(request.value(forHTTPHeaderField: "Authorization"))
        #expect(authorization.contains("SignedHeaders=content-type;host;"))
    }

    @Test func tunneledHostLeavesOutTheDefaultPortOfTheScheme() async throws {
        let https = try await tunneledRequest(profileHost: "DB.Example.Test", profilePort: 443, tlsMode: .require)
        #expect(https.value(forHTTPHeaderField: "Host") == "db.example.test")
        let http = try await tunneledRequest(profileHost: "db.example.test", profilePort: 80, tlsMode: .disable)
        #expect(http.value(forHTTPHeaderField: "Host") == "db.example.test")
        let httpOn443 = try await tunneledRequest(profileHost: "db.example.test", profilePort: 443, tlsMode: .disable)
        #expect(httpOn443.value(forHTTPHeaderField: "Host") == "db.example.test:443")
    }

    @Test func tunneledHostWithoutAProfilePortUsesThePortTheTunnelForwardsTo() async throws {
        let https = try await tunneledRequest(profileHost: "db.example.test", profilePort: nil, tlsMode: .require)
        #expect(https.value(forHTTPHeaderField: "Host") == "db.example.test")
        let http = try await tunneledRequest(profileHost: "db.example.test", profilePort: nil, tlsMode: .disable)
        #expect(http.value(forHTTPHeaderField: "Host") == "db.example.test:443")
    }

    @Test func tunneledIPv6HostIsBracketed() async throws {
        let request = try await tunneledRequest(profileHost: "fd00::5", profilePort: 8000, tlsMode: .disable)
        #expect(request.value(forHTTPHeaderField: "Host") == "[fd00::5]:8000")
        let bracketed = try await tunneledRequest(profileHost: "[fd00::5]", profilePort: 8000, tlsMode: .disable)
        #expect(bracketed.value(forHTTPHeaderField: "Host") == "[fd00::5]:8000")
    }

    @Test func directRequestSetsNoExplicitHostHeader() async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let client = try makeClient(host: host) { request, _ in
            (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["TableNames": []]))
        }
        _ = try await client.listTables()
        let request = try #require(DynamoDBStubURLProtocol.requests(for: host).first)
        #expect(request.value(forHTTPHeaderField: "Host") == nil)
    }

    // MARK: ping

    @Test func pingTrueOnSuccessFalseOnFailure() async throws {
        let hostOK = "dynamo-\(UUID().uuidString)".lowercased()
        let clientOK = try makeClient(host: hostOK) { request, _ in
            (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["TableNames": []]))
        }
        #expect(await clientOK.ping() == true)

        let hostBad = "dynamo-\(UUID().uuidString)".lowercased()
        let clientBad = try makeClient(host: hostBad) { request, _ in
            (dynamoStubResponse(request.url!, status: 500), dynamoStubJSON(["__type": "InternalServerError"]))
        }
        #expect(await clientBad.ping() == false)
    }

    // MARK: Native item API

    @Test func scanSendsTableAndLimitThenContinuesFromLastEvaluatedKey() async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let bodies = Box<[[String: Any]]>([])
        let client = try makeClient(host: host) { request, body in
            #expect(request.value(forHTTPHeaderField: "X-Amz-Target") == "DynamoDB_20120810.Scan")
            let json = dynamoStubBody(body)
            bodies.mutate { $0.append(json) }
            let response: [String: Any] = json["ExclusiveStartKey"] == nil
                ? ["Items": [["Artist": ["S": "Band1"]]], "LastEvaluatedKey": ["Artist": ["S": "Band1"]]]
                : ["Items": [["Artist": ["S": "Band2"]]]]
            return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(response))
        }
        let first = try await client.scan(table: "Music", limit: 1000, after: nil)
        let second = try await client.scan(table: "Music", limit: 1000, after: first)

        #expect(first.items.count == 1)
        #expect(first.lastEvaluatedKey != nil)
        #expect(second.lastEvaluatedKey == nil)
        #expect((second.items.first?["Artist"] as? [String: Any])?["S"] as? String == "Band2")
        let sent = bodies.wrappedValue
        #expect(sent.count == 2)
        #expect(NSDictionary(dictionary: sent[0]).isEqual(to: [
            "TableName": "Music", "Limit": 1000, "ReturnConsumedCapacity": "TOTAL",
        ]))
        #expect(NSDictionary(dictionary: sent[1]).isEqual(to: [
            "TableName": "Music", "Limit": 1000, "ReturnConsumedCapacity": "TOTAL",
            "ExclusiveStartKey": ["Artist": ["S": "Band1"]],
        ]))
    }

    /// The service reports the units a request consumed only when asked:
    /// https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_ExecuteStatement.html
    @Test func requestsTotalConsumedCapacity() async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let requested = Box<[String]>([])
        let units = Box<Any>(12.5)
        let client = try makeClient(host: host) { request, body in
            requested.mutate { $0.append(dynamoStubBody(body)["ReturnConsumedCapacity"] as? String ?? "") }
            return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON([
                "Items": [], "ConsumedCapacity": ["TableName": "T", "CapacityUnits": units.wrappedValue],
            ]))
        }
        let statement = try await client.executeStatement("SELECT * FROM \"T\"", nextToken: nil, limit: 10, effect: .reads)
        // A whole number arrives in the JSON without a fraction.
        units.mutate { $0 = 3 }
        let scan = try await client.scan(table: "T", limit: 10, after: nil)
        #expect(requested.wrappedValue == ["TOTAL", "TOTAL"])
        #expect(statement.consumedCapacity == 12.5)
        #expect(scan.consumedCapacity == 3)
    }

    @Test func nativeWriteSendsTheOperationTargetAndBody() async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let target = Box<String?>(nil)
        let sentBody = Box<[String: Any]>([:])
        let client = try makeClient(host: host) { request, body in
            target.mutate { $0 = request.value(forHTTPHeaderField: "X-Amz-Target") }
            sentBody.mutate { $0 = dynamoStubBody(body) }
            return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON([:]))
        }
        let request = try NativeWriteRequest.make(
            for: .delete(table: "Music", key: ["Artist": .string("Acme")]), partitionKey: nil
        )
        try await client.nativeWrite(request)
        #expect(target.wrappedValue == "DynamoDB_20120810.DeleteItem")
        #expect(NSDictionary(dictionary: sentBody.wrappedValue).isEqual(to: request.body))
    }

    @Test func nativeWriteConditionFailureMapsToQueryFailed() async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let client = try makeClient(host: host) { request, _ in
            let error: [String: Any] = [
                "__type": "com.amazonaws.dynamodb.v20120810#ConditionalCheckFailedException",
                "Message": "The conditional request failed",
            ]
            return (dynamoStubResponse(request.url!, status: 400), dynamoStubJSON(error))
        }
        let request = try NativeWriteRequest.make(
            for: .update(table: "Music", key: ["Artist": .string("Ghost")], values: ["a": .number("1")]),
            partitionKey: nil
        )
        do {
            try await client.nativeWrite(request)
            Issue.record("expected ConditionalCheckFailedException")
        } catch DriverError.queryFailed(let message, _, _) {
            #expect(message.hasPrefix("ConditionalCheckFailedException:"))
        }
    }
}
