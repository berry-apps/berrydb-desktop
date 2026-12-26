import BerryDriverKit
import Foundation
import Testing

@testable import BerryDriverDynamoDB

@Suite("DynamoDBConnection — statement routing, pagination, transaction statements")
struct DynamoDBConnectionTests {
 /// `init` calls `client.ping()` (fail-fast) which hits ListTables
    /// every stub handler below must answer that target too.
    private func makeConnection(
        host: String, handler: @escaping DynamoDBStubURLProtocol.Handler
    ) async throws -> DynamoDBConnection {
        let session = DynamoDBStubURLProtocol.session(host: host, handler: handler)
        let config = ConnectionConfig(
            driver: .dynamodb, name: "test", host: host, port: 8000, tlsMode: .disable,
            awsAccessKeyID: "fakeAccessKeyId", awsSecretAccessKey: "fakeSecretAccessKey", awsRegion: "us-east-1"
        )
        return try await DynamoDBConnection(config: config, session: session)
    }

    private func drain(
        _ stream: AsyncThrowingStream<ResultEvent, Error>
    ) async throws -> (columns: [ColumnMeta], rows: [[BerryValue]], stats: QueryStats?) {
        var columns: [ColumnMeta] = []
        var rows: [[BerryValue]] = []
        var stats: QueryStats?
        for try await event in stream {
            switch event {
            case .columns(let c): columns = c
            case .rows(let batch): rows += batch
            case .complete(let s): stats = s
            }
        }
        return (columns, rows, stats)
    }

    private static func target(_ request: URLRequest) -> String {
        request.value(forHTTPHeaderField: "X-Amz-Target") ?? ""
    }

    // MARK: Transaction statements

    /// Accepting one without an effect would tell the user that a ROLLBACK
    /// undid writes DynamoDB has already saved.
    @Test(arguments: [
        "BEGIN", "BEGIN TRANSACTION", "START TRANSACTION", "commit", "COMMIT;", "ROLLBACK", " ROLLBACK ;",
        "SAVEPOINT a", "RELEASE SAVEPOINT a",
    ])
    func transactionStatementIsRefusedWithoutARequest(sql: String) async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let executeStatementCalls = Box(0)
        let connection = try await makeConnection(host: host) { request, _ in
            if Self.target(request) == "DynamoDB_20120810.ExecuteStatement" {
                executeStatementCalls.mutate { $0 += 1 }
            }
            return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["TableNames": []]))
        }

        let error = try await #require(throws: DriverError.self) { try await drain(connection.execute(sql)) }

        guard case .unsupported(let detail) = error else {
            Issue.record("unexpected error: \(error)")
            return
        }
        #expect(detail.contains("DynamoDB"))
        #expect(detail.contains("ROLLBACK"))
        #expect(executeStatementCalls.wrappedValue == 0)
    }

    // MARK: SELECT — pagination + column establishment from first non-empty page

    @Test func selectFollowsNextTokenAcrossPagesAndStreamsAllRows() async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let page = Box(0)
        let connection = try await makeConnection(host: host) { request, body in
            if Self.target(request) == "DynamoDB_20120810.ListTables" {
                return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["TableNames": []]))
            }
            page.mutate { $0 += 1 }
            switch page.wrappedValue {
            case 1:
                let response: [String: Any] = [
                    "Items": [["Artist": ["S": "Band1"]], ["Artist": ["S": "Band2"]]],
                    "NextToken": "tok-2",
                ]
                return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(response))
            case 2:
                #expect(dynamoStubBody(body)["NextToken"] as? String == "tok-2")
                let response: [String: Any] = ["Items": [["Artist": ["S": "Band3"]]]]
                return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(response))
            default:
                Issue.record("unexpected extra page fetch")
                return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["Items": []]))
            }
        }
        let result = try await drain(connection.execute(#"SELECT * FROM "Music""#))
        #expect(result.columns.map(\.name) == ["Artist"])
        #expect(result.rows == [[.text("Band1")], [.text("Band2")], [.text("Band3")]])
        #expect(page.wrappedValue == 2)
    }

    @Test func selectSkipsEmptyPagesWhenEstablishingColumns() async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let page = Box(0)
        let connection = try await makeConnection(host: host) { request, _ in
            if Self.target(request) == "DynamoDB_20120810.ListTables" {
                return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["TableNames": []]))
            }
            page.mutate { $0 += 1 }
            if page.wrappedValue == 1 {
                // Evaluated up to the page limit but everything got filtered out — still a NextToken.
                return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["Items": [], "NextToken": "tok"]))
            }
            return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["Items": [["X": ["N": "1"]]]]))
        }
        let result = try await drain(connection.execute(#"SELECT * FROM "T" WHERE "Y" = 1"#))
        #expect(result.columns.map(\.name) == ["X"])
        #expect(result.rows == [[.int(1)]])
    }

    // MARK: Write path — single call, INSERT rewritten first

    @Test func insertIsRewrittenToTupleFormBeforeSending() async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let sentStatement = Box<String?>(nil)
        let connection = try await makeConnection(host: host) { request, body in
            if Self.target(request) == "DynamoDB_20120810.ListTables" {
                return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["TableNames": []]))
            }
            sentStatement.mutate { $0 = dynamoStubBody(body)["Statement"] as? String }
            return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["Items": []]))
        }
        let sql = #"INSERT INTO "Music" ("Artist", "SongTitle") VALUES ('Acme Band', 'PartiQL Rocks')"#
        let result = try await drain(connection.execute(sql))
        #expect(sentStatement.wrappedValue == #"INSERT INTO "Music" VALUE {'Artist': 'Acme Band', 'SongTitle': 'PartiQL Rocks'}"#)
        #expect(result.stats?.rowsAffected == nil)
    }

    @Test func updateAndDeletePassThroughUnchanged() async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let sentStatements = Box<[String]>([])
        let connection = try await makeConnection(host: host) { request, body in
            if Self.target(request) == "DynamoDB_20120810.ListTables" {
                return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["TableNames": []]))
            }
            if let statement = dynamoStubBody(body)["Statement"] as? String {
                sentStatements.mutate { $0.append(statement) }
            }
            return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["Items": []]))
        }
        let update = #"UPDATE "Music" SET "Awards" = 1 WHERE "Artist" = 'Acme Band' AND "SongTitle" = 'PartiQL Rocks'"#
        let delete = #"DELETE FROM "Music" WHERE "Artist" = 'Acme Band' AND "SongTitle" = 'PartiQL Rocks'"#
        _ = try await drain(connection.execute(update))
        _ = try await drain(connection.execute(delete))
        #expect(sentStatements.wrappedValue == [update, delete])
    }

    // MARK: Control surface

    @Test func setDatabaseIsUnsupported() async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let connection = try await makeConnection(host: host) { request, _ in
            (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["TableNames": []]))
        }
        await #expect(throws: DriverError.self) {
            try await connection.setDatabase("anything")
        }
    }

    @Test func pingFalseAfterClose() async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let connection = try await makeConnection(host: host) { request, _ in
            (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["TableNames": []]))
        }
        #expect(await connection.ping())
        await connection.close()
        #expect(await connection.ping() == false)
    }

    @Test func connectThrowsWhenPingFails() async throws {
        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let session = DynamoDBStubURLProtocol.session(host: host) { request, _ in
            (dynamoStubResponse(request.url!, status: 400), dynamoStubJSON(["__type": "UnrecognizedClientException"]))
        }
        let config = ConnectionConfig(
            driver: .dynamodb, name: "test", host: host, port: 8000, tlsMode: .disable,
            awsAccessKeyID: "bad", awsSecretAccessKey: "bad", awsRegion: "us-east-1"
        )
        await #expect(throws: DriverError.self) {
            _ = try await DynamoDBConnection(config: config, session: session)
        }
    }
    /// Cancellation must abort the in-flight request rather than wait it out.
    ///
    /// Two earlier versions failed on the shared macos-15 runner, which has 3
    /// vCPUs. The first asserted a wall-clock bound: it measured 843 ms
    /// against a 700 ms limit while the stub slept 1 s, so cancellation had
    /// worked and only its propagation was slow. The second asserted that the
    /// stream threw before the stub finished sleeping, but it still raced a
    /// clock: a 30 ms `Task.sleep` scheduled the cancel, and under the fully
    /// parallel suite that task sometimes first ran after the stub's 1 s
    /// sleep had ended. Both also blocked the stub in `Thread.sleep`, and a
    /// stub handler runs on the single `com.apple.CFNetwork.CustomProtocols`
    /// thread shared by every URLSession in the process, so the sleep stalled
    /// every other test that talks to a stub.
    ///
    /// This version has no clock. The stub reports that the select request
    /// started and then leaves it in flight without blocking a thread. The
    /// cancel is issued only after that report, so the request is known to be
    /// in flight, and the stub never answers on its own, so the stream can end
    /// only because cancellation aborted the request. The stub also reports
    /// when the loading system stops the request, which shows the abort
    /// reached the transport instead of the caller merely giving up on it.
    ///
    /// A cancel that does nothing leaves the stream open, so the test would
    /// wait forever; the time limit exists only to turn that hang into a
    /// failure. With `cancelCurrentQuery` made a no-op the test fails after
    /// the 60 s limit, and a correct run takes a few seconds at most even
    /// under a loaded parallel suite.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func cancelCurrentQueryAbortsAnInFlightSelect(paged: Bool) async throws {
        let (started, signalStarted) = AsyncStream.makeStream(of: Void.self)
        let (stopped, signalStopped) = AsyncStream.makeStream(of: Void.self)

        let host = "dynamo-\(UUID().uuidString)".lowercased()
        let connection = try await makeConnection(host: host) { request, _ in
            if Self.target(request) == "DynamoDB_20120810.ListTables" {
                return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["TableNames": []]))
            }
            signalStarted.yield()
            throw DynamoDBStubURLProtocol.Suspend { signalStopped.yield() }
        }
        let sql = #"SELECT * FROM "Music""#
        let stream = paged
            ? connection.executePage(sql, rowBudget: 1000, resume: nil) : connection.execute(sql)
        Task {
            for await _ in started { break }
            connection.cancelCurrentQuery()
        }
        do {
            for try await _ in stream {}
            Issue.record("the select finished although its request was never answered")
        } catch DriverError.cancelled {
        } catch {
            Issue.record("cancelling an in-flight query must surface as DriverError.cancelled, got \(error)")
        }
        for await _ in stopped { break }
    }
}

// MARK: - Native fallback when IAM denies dynamodb:PartiQL*

extension DynamoDBConnectionTests {
    typealias Call = (target: String, body: [String: Any])

    static func newHost() -> String { "dynamo-\(UUID().uuidString)".lowercased() }

    /// Answers ListTables (the init ping) itself. Records every other call by
    /// short target name ("ExecuteStatement", "Scan", …) and lets the test
    /// choose each response.
    func makeRecordingConnection(
        respond: @escaping @Sendable (_ target: String, _ body: [String: Any]) -> (Int, [String: Any])
    ) async throws -> (DynamoDBConnection, Box<[Call]>) {
        let calls = Box<[Call]>([])
        let connection = try await makeConnection(host: Self.newHost()) { request, data in
            let target = Self.target(request).replacingOccurrences(of: "DynamoDB_20120810.", with: "")
            if target == "ListTables" {
                return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["TableNames": []]))
            }
            let body = dynamoStubBody(data)
            calls.mutate { $0.append((target, body)) }
            let (status, json) = respond(target, body)
            return (dynamoStubResponse(request.url!, status: status), dynamoStubJSON(json))
        }
        return (connection, calls)
    }

    static func targets(_ calls: Box<[Call]>) -> [String] {
        calls.wrappedValue.map { $0.target }
    }

    /// The error AWS returns for a denied action. `ACCOUNT` stands in for an account id.
    static func accessDenied(_ action: String, explicitDeny: Bool = false) -> (Int, [String: Any]) {
        let reason = explicitDeny
            ? "with an explicit deny in a service control policy"
            : "because no identity-based policy allows the dynamodb:\(action) action"
        return (400, [
            "__type": "com.amazon.coral.service#AccessDeniedException",
            "Message": "User: arn:aws:iam::ACCOUNT:user/test is not authorized to perform: "
                + "dynamodb:\(action) on resource: arn:aws:dynamodb:us-east-1:ACCOUNT:table/Music \(reason)",
        ])
    }

    /// Exactly what TableTabState.reload sends for an unfiltered, unsorted page.
    static let gridSelect = PartiQLDialect().select(
        from: TableRef(name: "Music"), whereClause: nil, orderBy: nil, limit: 1000
    )

    // MARK: SELECT

    @Test func permittedPartiQLSelectNeverTouchesScan() async throws {
        let (connection, calls) = try await makeRecordingConnection { _, _ in
            (200, ["Items": [["Artist": ["S": "Band1"]]]])
        }
        let result = try await drain(connection.execute(Self.gridSelect))
        #expect(result.rows == [[.text("Band1")]])
        #expect(Self.targets(calls) == ["ExecuteStatement"])
    }

    @Test func deniedPlainSelectFallsBackToPaginatedScanAndRemembers() async throws {
        let (connection, calls) = try await makeRecordingConnection { target, body in
            switch target {
            case "ExecuteStatement":
                return Self.accessDenied("PartiQLSelect")
            case "Scan" where body["ExclusiveStartKey"] == nil:
                return (200, [
                    "Items": [["Artist": ["S": "Band1"]]],
                    "LastEvaluatedKey": ["Artist": ["S": "Band1"]],
                ])
            case "Scan":
                // "Year" never appeared on the first page, so it is dropped —
                // the same first-page column rule the PartiQL path has.
                return (200, ["Items": [["Artist": ["S": "Band2"], "Year": ["N": "1999"]]]])
            default:
                return (500, [:])
            }
        }
        let first = try await drain(connection.execute(Self.gridSelect))
        #expect(first.columns.map(\.name) == ["Artist"])
        #expect(first.rows == [[.text("Band1")], [.text("Band2")]])
        #expect(first.stats != nil)
        #expect(Self.targets(calls) == ["ExecuteStatement", "Scan", "Scan"])
        #expect(NSDictionary(dictionary: calls.wrappedValue[1].body).isEqual(to: [
            "TableName": "Music", "Limit": 1000, "ReturnConsumedCapacity": "TOTAL",
        ]))

        // Second browse: the denial is remembered, so no PartiQL round trip.
        _ = try await drain(connection.execute(Self.gridSelect))
        #expect(Self.targets(calls) == ["ExecuteStatement", "Scan", "Scan", "Scan", "Scan"])
    }

    @Test(arguments: [
        PartiQLDialect().select(
            from: TableRef(name: "Music"), whereClause: nil, orderBy: ("Artist", false), limit: 1000
        ),
        #"SELECT "Artist" FROM "Music""#,
    ])
    func deniedSelectThatTheItemAPICannotAnswerKeepsThePartiQLError(sql: String) async throws {
        let (connection, calls) = try await makeRecordingConnection { _, _ in Self.accessDenied("PartiQLSelect") }
        do {
            _ = try await drain(connection.execute(sql))
            Issue.record("expected the PartiQL AccessDeniedException")
        } catch DriverError.queryFailed(let message, _, _) {
            #expect(message.contains("dynamodb:PartiQLSelect"))
        }
        #expect(Self.targets(calls) == ["ExecuteStatement"])
    }

    private static var music: [String: Any] { ["Table": [
        "TableName": "Music",
        "KeySchema": [["AttributeName": "Artist", "KeyType": "HASH"], ["AttributeName": "Song", "KeyType": "RANGE"]],
        "AttributeDefinitions": [
            ["AttributeName": "Artist", "AttributeType": "S"], ["AttributeName": "Song", "AttributeType": "S"],
        ],
    ]] }

    /// A lookup by key stays one: it is a Query, on every page.
    @Test func aDeniedFilterOnTheKeyIsAQueryAndSoIsItsNextPage() async throws {
        let (connection, calls) = try await makeRecordingConnection { target, body in
            switch target {
            case "DescribeTable": return (200, Self.music)
            case "Query" where body["ExclusiveStartKey"] == nil:
                return (200, ["Items": [["Song": ["S": "a"]]], "LastEvaluatedKey": ["Song": ["S": "a"]]])
            case "Query": return (200, ["Items": [["Song": ["S": "b"]]]])
            default: return Self.accessDenied("PartiQLSelect")
            }
        }
        let sql = PartiQLDialect().select(
            from: TableRef(name: "Music"), whereClause: #""Artist" = 'Acme' AND "Year" = 1999"#, orderBy: ("Song", false),
            limit: 1000
        )
        let first = try await drain(connection.executePage(sql, rowBudget: 1, resume: nil))
        #expect(first.rows == [[.text("a")]])
        let resume = try #require(first.stats?.resume)
        let second = try await drain(connection.executePage(sql, rowBudget: 1, resume: resume))
        #expect(second.rows == [[.text("b")]])
        #expect(Self.targets(calls).filter { $0 != "DescribeTable" } == ["ExecuteStatement", "Query", "Query"])
        let query = try #require(calls.wrappedValue.first { $0.target == "Query" }).body
        #expect(query["KeyConditionExpression"] as? String == "#a0 = :v0")
        #expect(query["FilterExpression"] as? String == "#a1 = :v1")
        #expect(query["ScanIndexForward"] as? Bool == false)
        #expect(query["Limit"] != nil)
    }

    /// The denial came first, but the user ended the read.
    @Test(.timeLimit(.minutes(1)))
    func aStopWhileTheKeysAreReadIsNoDenial() async throws {
        let (started, signalStarted) = AsyncStream.makeStream(of: Void.self)
        let connection = try await makeConnection(host: Self.newHost()) { request, _ in
            switch Self.target(request) {
            case "DynamoDB_20120810.ListTables":
                return (dynamoStubResponse(request.url!, status: 200), dynamoStubJSON(["TableNames": []]))
            case "DynamoDB_20120810.DescribeTable":
                signalStarted.yield()
                throw DynamoDBStubURLProtocol.Suspend {}
            default:
                let (status, json) = Self.accessDenied("PartiQLSelect")
                return (dynamoStubResponse(request.url!, status: status), dynamoStubJSON(json))
            }
        }
        let stream = connection.execute(Self.filtered)
        Task {
            for await _ in started { break }
            connection.cancelCurrentQuery()
        }
        do {
            for try await _ in stream {}
            Issue.record("the read finished although the keys never came")
        } catch DriverError.cancelled {
        } catch {
            Issue.record("expected DriverError.cancelled, got \(error)")
        }
    }

    @Test func aDeniedFilterWithoutTheKeysKeepsThePartiQLError() async throws {
        let (connection, calls) = try await makeRecordingConnection { target, _ in
            Self.accessDenied(target == "DescribeTable" ? "DescribeTable" : "PartiQLSelect")
        }
        do {
            _ = try await drain(connection.execute(Self.filtered))
            Issue.record("expected the PartiQL AccessDeniedException")
        } catch DriverError.queryFailed(let message, _, _) {
            #expect(message.contains("dynamodb:PartiQLSelect"))
        }
        #expect(!Self.targets(calls).contains("Scan"))
    }

    @Test func explicitDenyWordingAlsoFallsBack() async throws {
        let (connection, calls) = try await makeRecordingConnection { target, _ in
            target == "Scan"
                ? (200, ["Items": [["Artist": ["S": "Band1"]]]])
                : Self.accessDenied("PartiQLSelect", explicitDeny: true)
        }
        let result = try await drain(connection.execute(Self.gridSelect))
        #expect(result.rows == [[.text("Band1")]])
        #expect(Self.targets(calls) == ["ExecuteStatement", "Scan"])
    }

    @Test func nonAccessDeniedErrorsNeverFallBack() async throws {
        let (connection, calls) = try await makeRecordingConnection { _, _ in
            (400, [
                "__type": "com.amazonaws.dynamodb.v20120810#ResourceNotFoundException",
                "Message": "Requested resource not found",
            ])
        }
        do {
            _ = try await drain(connection.execute(Self.gridSelect))
            Issue.record("expected ResourceNotFoundException")
        } catch DriverError.queryFailed(let message, let status, let fields) {
            #expect(message.hasPrefix("ResourceNotFoundException:"))
            #expect(status == 400 && fields?.code == "ResourceNotFoundException")
        }
        #expect(Self.targets(calls) == ["ExecuteStatement"])
    }

    /// Nothing says that the statement was wrong.
    @Test func anErrorOfTheServiceIsNoneOfTheStatement() async throws {
        let (connection, _) = try await makeRecordingConnection { _, _ in
            (500, ["__type": "com.amazonaws.dynamodb.v20120810#InternalServerError", "Message": "Internal error"])
        }
        do {
            _ = try await drain(connection.execute(Self.gridSelect))
            Issue.record("expected InternalServerError")
        } catch DriverError.queryFailed(let message, let status, let fields) {
            #expect(message == "InternalServerError: Internal error" && status == 500 && fields == nil)
        }
    }

    /// The write may have been carried out, so it is not called failed.
    @Test(arguments: [500, 503])
    func anErrorOfTheServiceLeavesAWriteOpen(status: Int) async throws {
        let (connection, calls) = try await makeRecordingConnection { _, _ in (status, ["Message": "Internal error"]) }
        do {
            _ = try await drain(connection.execute("DELETE FROM \"Music\" WHERE \"Artist\" = 'a'"))
            Issue.record("the write succeeded")
        } catch {
            #expect((error as? DriverError)?.isWriteOutcomeUnknown == true, "\(error)")
        }
        #expect(Self.targets(calls) == ["ExecuteStatement"])
    }

    @Test func denialAfterRowsWereDeliveredSurfacesWithoutScanFallback() async throws {
        let (connection, calls) = try await makeRecordingConnection { target, body in
            guard target == "ExecuteStatement" else { return (500, [:]) }
            if body["NextToken"] == nil {
                return (200, ["Items": [["Artist": ["S": "Band1"]]], "NextToken": "t1"])
            }
            return Self.accessDenied("PartiQLSelect")
        }
        do {
            _ = try await drain(connection.execute(Self.gridSelect))
            Issue.record("expected the PartiQL AccessDeniedException")
        } catch DriverError.queryFailed(let message, _, _) {
            #expect(message.contains("dynamodb:PartiQLSelect"))
        }
        #expect(Self.targets(calls) == ["ExecuteStatement", "ExecuteStatement"])
    }

    @Test func scanDeniedTooSurfacesTheScanError() async throws {
        let (connection, _) = try await makeRecordingConnection { target, _ in
            Self.accessDenied(target == "Scan" ? "Scan" : "PartiQLSelect")
        }
        do {
            _ = try await drain(connection.execute(Self.gridSelect))
            Issue.record("expected the Scan AccessDeniedException")
        } catch DriverError.queryFailed(let message, _, _) {
            #expect(message.contains("dynamodb:Scan"))
        }
    }

    // MARK: Writes — exactly the shapes ChangeSet.statements generates

    static let update = #"UPDATE "Music" SET "Status" = 'live' WHERE "Artist" = 'Acme' AND "SongTitle" = 'Hit'"#
    static let insert = #"INSERT INTO "Music" ("Artist", "SongTitle") VALUES ('Acme', 'Hit')"#
    static let insert2 = #"INSERT INTO "Music" ("Artist", "SongTitle") VALUES ('Acme', 'Hit 2')"#
    static let delete = #"DELETE FROM "Music" WHERE "Artist" = 'Acme' AND "SongTitle" = 'Hit'"#

    static func describedMusic() -> [String: Any] {
        ["Table": ["TableName": "Music", "KeySchema": [
            ["AttributeName": "Artist", "KeyType": "HASH"],
            ["AttributeName": "SongTitle", "KeyType": "RANGE"],
        ]]]
    }

    @Test func permittedPartiQLWritesNeverTouchTheItemAPI() async throws {
        let (connection, calls) = try await makeRecordingConnection { _, _ in (200, ["Items": []]) }
        for sql in [Self.insert, Self.update, Self.delete] {
            _ = try await drain(connection.execute(sql))
        }
        #expect(Self.targets(calls) == ["ExecuteStatement", "ExecuteStatement", "ExecuteStatement"])
    }

    @Test func deniedUpdateFallsBackToConditionalUpdateItemAndRemembers() async throws {
        let (connection, calls) = try await makeRecordingConnection { target, _ in
            target == "ExecuteStatement" ? Self.accessDenied("PartiQLUpdate") : (200, [:])
        }
        let result = try await drain(connection.execute(Self.update))
        _ = try await drain(connection.execute(Self.update))

        #expect(Self.targets(calls) == ["ExecuteStatement", "UpdateItem", "UpdateItem"])
        let expected = try NativeWriteRequest.make(
            for: try #require(PartiQLNativeTranslation.write(Self.update)), partitionKey: nil
        )
        #expect(NSDictionary(dictionary: calls.wrappedValue[1].body).isEqual(to: expected.body))
        #expect(result.stats != nil)
        #expect(result.stats?.rowsAffected == nil)
    }

    @Test func deniedInsertDescribesTheTableOnceAndPutsConditionally() async throws {
        let (connection, calls) = try await makeRecordingConnection { target, _ in
            switch target {
            case "ExecuteStatement": return Self.accessDenied("PartiQLInsert")
            case "DescribeTable": return (200, Self.describedMusic())
            default: return (200, [:])
            }
        }
        _ = try await drain(connection.execute(Self.insert))
        _ = try await drain(connection.execute(Self.insert2))

        #expect(Self.targets(calls) == ["ExecuteStatement", "DescribeTable", "PutItem", "PutItem"])
        let put = calls.wrappedValue[2].body
        #expect(put["ConditionExpression"] as? String == "attribute_not_exists(#pk)")
        #expect(put["ExpressionAttributeNames"] as? [String: String] == ["#pk": "Artist"])
        let item = put["Item"] as? [String: Any]
        #expect((item?["SongTitle"] as? [String: Any])?["S"] as? String == "Hit")
    }

    @Test func deniedDeleteFallsBackToDeleteItem() async throws {
        let (connection, calls) = try await makeRecordingConnection { target, _ in
            target == "ExecuteStatement" ? Self.accessDenied("PartiQLDelete") : (200, [:])
        }
        _ = try await drain(connection.execute(Self.delete))
        #expect(Self.targets(calls) == ["ExecuteStatement", "DeleteItem"])
        #expect(NSDictionary(dictionary: calls.wrappedValue[1].body).isEqual(to: [
            "TableName": "Music",
            "Key": ["Artist": ["S": "Acme"], "SongTitle": ["S": "Hit"]],
        ]))
    }

    @Test func deniedWriteBerryDBCannotTranslateKeepsThePartiQLError() async throws {
        let (connection, calls) = try await makeRecordingConnection { _, _ in Self.accessDenied("PartiQLUpdate") }
        let binaryEdit = #"UPDATE "Music" SET "Blob" = X'dead' WHERE "Artist" = 'Acme' AND "SongTitle" = 'Hit'"#
        do {
            _ = try await drain(connection.execute(binaryEdit))
            Issue.record("expected the PartiQL AccessDeniedException")
        } catch DriverError.queryFailed(let message, _, _) {
            #expect(message.contains("dynamodb:PartiQLUpdate"))
        }
        #expect(Self.targets(calls) == ["ExecuteStatement"])
    }

    @Test func denialIsRememberedPerAction() async throws {
        let (connection, calls) = try await makeRecordingConnection { target, body in
            let statement = body["Statement"] as? String ?? ""
            if target == "ExecuteStatement", statement.hasPrefix("UPDATE") {
                return Self.accessDenied("PartiQLUpdate")
            }
            return (200, ["Items": []])
        }
        _ = try await drain(connection.execute(Self.update))
        _ = try await drain(connection.execute(Self.insert))
        _ = try await drain(connection.execute(Self.gridSelect))
        #expect(Self.targets(calls) == ["ExecuteStatement", "UpdateItem", "ExecuteStatement", "ExecuteStatement"])
    }

    @Test func denialIsRememberedPerTable() async throws {
        let (connection, calls) = try await makeRecordingConnection { target, body in
            let statement = body["Statement"] as? String ?? ""
            if target == "ExecuteStatement", statement.contains("\"Music\"") {
                return Self.accessDenied("PartiQLUpdate")
            }
            return (200, ["Items": []])
        }
        let other = Self.update.replacingOccurrences(of: "\"Music\"", with: "\"Other\"")
        _ = try await drain(connection.execute(Self.update))
        _ = try await drain(connection.execute(other))
        #expect(Self.targets(calls) == ["ExecuteStatement", "UpdateItem", "ExecuteStatement"])
    }

    @Test func failedNativeFallbackIsNotRemembered() async throws {
        let (connection, calls) = try await makeRecordingConnection { target, _ in
            Self.accessDenied(target == "UpdateItem" ? "UpdateItem" : "PartiQLUpdate")
        }
        for _ in 0..<2 {
            do {
                _ = try await drain(connection.execute(Self.update))
                Issue.record("expected the UpdateItem AccessDeniedException")
            } catch DriverError.queryFailed(let message, _, _) {
                #expect(message.contains("dynamodb:UpdateItem"))
            }
        }
        #expect(Self.targets(calls) == ["ExecuteStatement", "UpdateItem", "ExecuteStatement", "UpdateItem"])
    }
}

// MARK: - Reads bounded by a row budget

extension DynamoDBConnectionTests {
    /// Answers ExecuteStatement and Scan from a table of `count` numbered
    /// items, at most `pageSize` per request, as the 1 MB page limit does.
    /// The position is a token for ExecuteStatement and a key for Scan.
    /// `matching` drops items after they were evaluated, as a WHERE does.
    static func table(
        count: Int, pageSize: Int, capacity: Double? = 0.5,
        matching: @escaping @Sendable (Int) -> Bool = { _ in true },
        attributes: @escaping @Sendable (Int) -> [String: Any] = { ["n": ["N": "\($0)"]] }
    ) -> @Sendable (_ target: String, _ body: [String: Any]) -> (Int, [String: Any]) {
        { target, body in
            let key = (body["ExclusiveStartKey"] as? [String: [String: String]])?["n"]?["N"]
            let start = Int(body["NextToken"] as? String ?? key ?? "0") ?? 0
            let end = min(count, start + min(pageSize, body["Limit"] as? Int ?? pageSize))
            var response: [String: Any] = ["Items": (start..<end).filter(matching).map(attributes)]
            if end < count {
                if target == "Scan" {
                    response["LastEvaluatedKey"] = ["n": ["N": "\(end)"]]
                } else {
                    response["NextToken"] = "\(end)"
                }
            }
            if let capacity { response["ConsumedCapacity"] = ["TableName": "T", "CapacityUnits": capacity] }
            return (200, response)
        }
    }

    static func numbers(_ range: Range<Int>) -> [[BerryValue]] { range.map { [.int(Int64($0))] } }

    static let filtered = #"SELECT * FROM "Music" WHERE "Year" = 1999"#

    @Test func pagedReadStopsAtRowBudget() async throws {
        let (connection, calls) = try await makeRecordingConnection(respond: Self.table(count: 5000, pageSize: 400))
        let result = try await drain(connection.executePage(Self.gridSelect, rowBudget: 1000, resume: nil))
        #expect(result.rows == Self.numbers(0..<1000))
        #expect(result.stats?.resume != nil)
        #expect(result.stats?.rowsAffected == nil)
        // Three pages of 400 hold the 1000 rows; the fourth is not requested.
        #expect(Self.targets(calls) == ["ExecuteStatement", "ExecuteStatement", "ExecuteStatement"])
        #expect(calls.wrappedValue.map { $0.body["NextToken"] as? String } == [nil, "400", "800"])
        #expect(result.stats?.consumedCapacity == 1.5)
    }

    /// A small budget must not evaluate, and bill, a full page of 1000 items.
    @Test func pagedReadEvaluatesNoMoreItemsPerRequestThanItsBudget() async throws {
        let (connection, calls) = try await makeRecordingConnection(respond: Self.table(count: 5000, pageSize: 5000))
        let small = try await drain(connection.executePage(Self.gridSelect, rowBudget: 100, resume: nil))
        let large = try await drain(connection.executePage(Self.gridSelect, rowBudget: 5000, resume: nil))
        #expect(small.rows.count == 100)
        #expect(large.rows.count == 5000)
        #expect(calls.wrappedValue.map { $0.body["Limit"] as? Int } == [100, 1000, 1000, 1000, 1000, 1000])
    }

    @Test func pagedReadThatReachesTheEndHasNoCursor() async throws {
        let (connection, calls) = try await makeRecordingConnection(respond: Self.table(count: 700, pageSize: 400))
        let result = try await drain(connection.executePage(Self.gridSelect, rowBudget: 1000, resume: nil))
        #expect(result.rows == Self.numbers(0..<700))
        #expect(result.stats != nil)
        #expect(result.stats?.resume == nil)
        #expect(calls.wrappedValue.count == 2)
    }

    @Test func emptyPageWithNextTokenContinuesWithinRequestCap() async throws {
        let cap = DynamoDBConnection.maxRequestsPerPagedRead
        let last = cap * 1000 - 1
        let (connection, calls) = try await makeRecordingConnection(
            respond: Self.table(count: 1_000_000, pageSize: 1000, matching: { $0 == last })
        )
        // The only match is in the last page the cap allows.
        let found = try await drain(connection.executePage(Self.filtered, rowBudget: 1000, resume: nil))
        #expect(found.rows == Self.numbers(last..<(last + 1)))
        #expect(calls.wrappedValue.count == cap)

        // From there on nothing matches: the read gives up after as many
        // requests and says where it stopped instead of scanning on.
        let nothing = try await drain(connection.executePage(
            Self.filtered, rowBudget: 1000, resume: try #require(found.stats?.resume)
        ))
        #expect(nothing.rows.isEmpty)
        #expect(nothing.stats?.resume != nil)
        #expect(calls.wrappedValue.count == 2 * cap)
        #expect(calls.wrappedValue[cap].body["NextToken"] as? String == "\(cap * 1000)")
        #expect(nothing.stats?.consumedCapacity == Double(cap) * 0.5)
    }

    @Test func resumeCursorLoadsNextPage() async throws {
        let (connection, calls) = try await makeRecordingConnection(respond: Self.table(count: 1300, pageSize: 400))
        let first = try await drain(connection.executePage(Self.gridSelect, rowBudget: 500, resume: nil))
        #expect(first.rows == Self.numbers(0..<500))
        let requests = calls.wrappedValue.count

        // The page that crossed the budget held 300 more items. They come
        // first, without being read again, then the read goes on after them.
        let second = try await drain(connection.executePage(
            Self.gridSelect, rowBudget: 500, resume: try #require(first.stats?.resume)
        ))
        #expect(second.rows == Self.numbers(500..<1000))
        #expect(second.columns == first.columns)
        #expect(calls.wrappedValue.count == requests + 1)
        #expect(calls.wrappedValue.last?.body["NextToken"] as? String == "800")
        #expect(second.stats?.consumedCapacity == 0.5)

        let third = try await drain(connection.executePage(
            Self.gridSelect, rowBudget: 500, resume: try #require(second.stats?.resume)
        ))
        #expect(third.rows == Self.numbers(1000..<1300))
        #expect(third.stats?.resume == nil)
    }

    @Test func itemsLeftOfTheLastPageNeedNoRequest() async throws {
        let (connection, calls) = try await makeRecordingConnection(respond: Self.table(count: 600, pageSize: 400))
        let first = try await drain(connection.executePage(Self.gridSelect, rowBudget: 500, resume: nil))
        #expect(calls.wrappedValue.count == 2)
        let rest = try await drain(connection.executePage(
            Self.gridSelect, rowBudget: 500, resume: try #require(first.stats?.resume)
        ))
        #expect(rest.rows == Self.numbers(500..<600))
        #expect(rest.stats?.resume == nil)
        #expect(rest.stats?.consumedCapacity == nil)
        #expect(calls.wrappedValue.count == 2)
    }

    /// Items need not share attributes, so the columns of a resumed read
    /// come from the read it continues; otherwise its rows would not line up
    /// with those already shown.
    @Test func resumedReadKeepsTheColumnsOfTheFirstRead() async throws {
        let (connection, _) = try await makeRecordingConnection(respond: Self.table(
            count: 200, pageSize: 100,
            attributes: { $0 < 100 ? ["a": ["N": "\($0)"], "b": ["S": "x"]] : ["a": ["N": "\($0)"], "c": ["S": "y"]] }
        ))
        let first = try await drain(connection.executePage(Self.gridSelect, rowBudget: 100, resume: nil))
        let second = try await drain(connection.executePage(
            Self.gridSelect, rowBudget: 100, resume: try #require(first.stats?.resume)
        ))
        #expect(first.columns.map(\.name) == ["a", "b"])
        #expect(second.columns == first.columns)
        #expect(second.rows.count == 100)
        #expect(second.rows.first == [.int(100), .null])
    }

    @Test func pagedScanFallbackResumesFromLastEvaluatedKey() async throws {
        let table = Self.table(count: 3000, pageSize: 400)
        let (connection, calls) = try await makeRecordingConnection { target, body in
            target == "ExecuteStatement" ? Self.accessDenied("PartiQLSelect") : table(target, body)
        }
        let first = try await drain(connection.executePage(Self.gridSelect, rowBudget: 1000, resume: nil))
        #expect(first.rows == Self.numbers(0..<1000))
        #expect(first.stats?.consumedCapacity == 1.5)

        let second = try await drain(connection.executePage(
            Self.gridSelect, rowBudget: 1000, resume: try #require(first.stats?.resume)
        ))
        #expect(second.rows == Self.numbers(1000..<2000))
        #expect(Self.targets(calls) == ["ExecuteStatement"] + Array(repeating: "Scan", count: 5))
        let resumed = calls.wrappedValue.dropFirst(4).first?.body["ExclusiveStartKey"] as? [String: [String: String]]
        #expect(resumed?["n"]?["N"] == "1200")
    }

    /// Scan starts at the top of the table, so falling back to it here would
    /// deliver the first rows again.
    @Test func denialOnAResumedReadDoesNotRestartWithScan() async throws {
        let table = Self.table(count: 3000, pageSize: 1000)
        let (connection, calls) = try await makeRecordingConnection { target, body in
            body["NextToken"] == nil ? table(target, body) : Self.accessDenied("PartiQLSelect")
        }
        let first = try await drain(connection.executePage(Self.gridSelect, rowBudget: 1000, resume: nil))
        let resume = try #require(first.stats?.resume)
        do {
            _ = try await drain(connection.executePage(Self.gridSelect, rowBudget: 1000, resume: resume))
            Issue.record("expected the PartiQL AccessDeniedException")
        } catch DriverError.queryFailed(let message, _, _) {
            #expect(message.contains("dynamodb:PartiQLSelect"))
        }
        #expect(Self.targets(calls) == ["ExecuteStatement", "ExecuteStatement"])
    }

    /// The editor passes its row limit with every statement it runs.
    @Test func pagedReadOfAWriteRunsItOnceUnbounded() async throws {
        let (connection, calls) = try await makeRecordingConnection { _, _ in
            (200, ["Items": [], "ConsumedCapacity": ["TableName": "Music", "CapacityUnits": 1]])
        }
        let result = try await drain(connection.executePage(Self.update, rowBudget: 1000, resume: nil))
        await #expect(throws: DriverError.self) {
            try await drain(connection.executePage("COMMIT", rowBudget: 1000, resume: nil))
        }
        #expect(Self.targets(calls) == ["ExecuteStatement"])
        #expect(calls.wrappedValue.first?.body["Limit"] == nil)
        #expect(result.stats?.resume == nil)
        // A write consumes write units, which are not what the field reports.
        #expect(result.stats != nil)
        #expect(result.stats?.consumedCapacity == nil)
    }

    @Test func executeReadsEveryPageAndReportsItsCapacity() async throws {
        let pages = DynamoDBConnection.maxRequestsPerPagedRead + 10
        let (connection, calls) = try await makeRecordingConnection(respond: Self.table(count: pages * 10, pageSize: 10))
        let result = try await drain(connection.execute(Self.gridSelect))
        #expect(result.rows == Self.numbers(0..<(pages * 10)))
        #expect(calls.wrappedValue.count == pages)
        #expect(result.stats?.resume == nil)
        #expect(result.stats?.consumedCapacity == Double(pages) * 0.5)
    }

    /// dynamodb-local 3.3.2 answers ExecuteStatement without ConsumedCapacity
    /// although the request asks for it.
    @Test func capacityTheServerDoesNotReportStaysUnknown() async throws {
        let (connection, _) = try await makeRecordingConnection(respond: Self.table(count: 5, pageSize: 10, capacity: nil))
        let result = try await drain(connection.executePage(Self.gridSelect, rowBudget: 1000, resume: nil))
        #expect(result.stats != nil)
        #expect(result.stats?.consumedCapacity == nil)
    }

    @Test func cursorOfAnotherDriverIsRefused() async throws {
        let (connection, calls) = try await makeRecordingConnection(respond: Self.table(count: 5, pageSize: 10))
        await #expect(throws: DriverError.self) {
            _ = try await drain(connection.executePage(
                Self.gridSelect, rowBudget: 10, resume: PageCursor(sql: Self.gridSelect, position: 3)
            ))
        }
        #expect(calls.wrappedValue.isEmpty)
    }

    /// An editor tab can move to another connection and keep its results.
    /// Two accounts can hold a table of the same name, and rows of one must
    /// not end up below rows of the other.
    @Test(arguments: [true, false])
    func cursorOfAnotherConnectionIsRefused(partiQLAllowed: Bool) async throws {
        let table = Self.table(count: 3000, pageSize: 1000)
        let respond: @Sendable (String, [String: Any]) -> (Int, [String: Any]) = { target, body in
            partiQLAllowed || !target.hasSuffix("ExecuteStatement")
                ? table(target, body) : Self.accessDenied("PartiQLSelect")
        }
        let (first, _) = try await makeRecordingConnection(respond: respond)
        let page = try await drain(first.executePage(Self.gridSelect, rowBudget: 1000, resume: nil))
        let cursor = try #require(page.stats?.resume)

        let (second, calls) = try await makeRecordingConnection(respond: respond)
        await #expect(throws: DriverError.self) {
            _ = try await drain(second.executePage(Self.gridSelect, rowBudget: 1000, resume: cursor))
        }
        #expect(calls.wrappedValue.isEmpty)
    }
}
