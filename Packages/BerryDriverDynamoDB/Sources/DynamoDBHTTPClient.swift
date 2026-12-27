import BerryDriverKit
import Foundation

/// Signed REST/JSON client for the DynamoDB HTTP API — zero vendored
/// dependency, same shape as `QdrantHTTPClient`
/// but with AWS SigV4 signing instead of a bearer header. Every method
/// maps failures to `DriverError` so `DynamoDBConnection` never touches
/// HTTP/JSON details directly.
struct DynamoDBHTTPClient: Sendable {
    let baseURL: URL
    let region: String
    let credentials: SigV4Signer.Credentials
    let session: HTTPDriverSession
    /// The `Host` header to send and sign instead of the one URLSession
    /// derives from `baseURL`; nil on a direct connection. See
    /// `tunneledHostHeader(for:scheme:)`.
    let hostHeader: String?

    /// `config.host` set (non-empty) → explicit endpoint, the shape used for
 /// dynamodb-local and for self-hosted-behind-
    /// SSH-tunnel setups. Otherwise the endpoint is derived from
    /// `awsRegion` — the normal shape for real AWS, where DynamoDB is always
    /// reached at `dynamodb.{region}.amazonaws.com`, not a user-chosen host.
    init(config: ConnectionConfig, session: HTTPDriverSession? = nil) throws {
        guard let accessKey = config.awsAccessKeyID, !accessKey.isEmpty,
              let secretKey = config.awsSecretAccessKey, !secretKey.isEmpty else {
            throw DriverError.connectionFailed("Missing AWS access key / secret access key")
        }
        let region = (config.awsRegion?.isEmpty == false) ? config.awsRegion! : "us-east-1"
        self.region = region
        self.credentials = SigV4Signer.Credentials(
            accessKeyID: accessKey, secretAccessKey: secretKey, sessionToken: config.awsSessionToken
        )

        if let host = config.host, !host.isEmpty {
            var components = URLComponents()
            components.scheme = config.tlsMode == .disable ? "http" : "https"
            components.host = host
            components.port = config.port ?? 8000
            guard let url = components.url else {
                throw DriverError.connectionFailed("Invalid host/port")
            }
            self.baseURL = url
        } else {
            guard Self.isRegionName(region), let url = URL(string: "https://dynamodb.\(region).amazonaws.com") else {
                throw DriverError.noAWSRegion(region)
            }
            self.baseURL = url
        }
        self.hostHeader = Self.tunneledHostHeader(for: config, scheme: baseURL.scheme ?? "https")
        self.session = try session ?? HTTPDriverSession(config: config, endpoint: baseURL)
    }

    /// The region becomes a part of the host name, so it has only the
    /// characters that the codes of regions have
    /// (https://docs.aws.amazon.com/global-infrastructure/latest/regions/aws-regions.html).
    /// It is not checked for a connection with a host of its own, such as
    /// dynamodb-local: there it names the region of the signature only.
    private static func isRegionName(_ region: String) -> Bool {
        region.utf8.allSatisfy { byte in
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                || byte == UInt8(ascii: "-")
        }
    }

    /// Through an SSH tunnel `baseURL` dials 127.0.0.1 at the tunnel's local
    /// port, so the `Host` URLSession would send, and `SigV4Signer` would
    /// sign, names the tunnel instead of the server. SigV4 requires the
    /// `host` header in the signed headers
    /// (https://docs.aws.amazon.com/IAM/latest/UserGuide/create-signed-request.html,
    /// "Create a canonical request"), and a server that checks the signature
    /// computes it over the `Host` it receives, so both must name the
    /// profile's endpoint. The value follows botocore 1.45.1's
    /// `_host_from_url` (botocore/auth.py): lower case, an IPv6 address in
    /// brackets, and the port left out when it is the scheme's default.
    /// Without a profile port the tunnel forwards to 443, the DynamoDB
    /// default in `ConnectionConfig.openingTunnel`.
    ///
    /// Only the header changes: the connection and the certificate check
    /// still use `baseURL`, whose trust delegate checks the profile's host
    /// (`HTTPDriverSession`). Apple lists `Host` among the headers URLSession
    /// may ignore or overwrite
    /// (https://developer.apple.com/documentation/foundation/nsurlrequest#Reserved-HTTP-headers);
    /// on macOS 27.2.1 (CFNetwork 3896.200.61) a `Host` set on the request
    /// reached the server unchanged over HTTP/1.1, with and without TLS,
    /// checked by reading the raw request on a local socket.
    static func tunneledHostHeader(for config: ConnectionConfig, scheme: String) -> String? {
        guard config.throughSSHTunnel, let name = config.tlsServerName, !name.isEmpty else { return nil }
        var host = name.lowercased()
        if host.contains(":"), !host.hasPrefix("[") { host = "[\(host)]" }
        let port = config.tunnelTargetPort ?? 443
        let defaultPort = scheme == "http" ? 80 : 443
        return port == defaultPort ? host : "\(host):\(port)"
    }

    // MARK: - Request plumbing

    private func send(target: String, body: [String: Any], effect: HTTPRequestEffect) async throws -> [String: Any] {
        var request = URLRequest(url: baseURL)
        request.httpMethod = "POST"
        request.setValue("application/x-amz-json-1.0", forHTTPHeaderField: "Content-Type")
        request.setValue(target, forHTTPHeaderField: "X-Amz-Target")
        if let hostHeader { request.setValue(hostHeader, forHTTPHeaderField: "Host") }

        let bodyData: Data
        do {
            bodyData = try JSONSerialization.data(withJSONObject: body)
        } catch {
            throw DriverError.queryFailed(message: "Could not encode request body: \(error.localizedDescription)", code: nil)
        }
        request.httpBody = bodyData
        SigV4Signer.sign(&request, body: bodyData, credentials: credentials, region: region, service: "dynamodb")

        let (data, response) = try await session.data(for: request, effect: effect)
        guard let http = response as? HTTPURLResponse else {
            throw DriverError.connectionFailed("Non-HTTP response from DynamoDB")
        }
        if HTTPDriverSession.isRedirect(http) {
            throw DriverError.connectionFailed("Refused HTTP \(http.statusCode) redirect from DynamoDB")
        }
        // After status 500 a write "may have succeeded or failed"
        // (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Programming.Errors.html#Programming.Errors.MessagesAndCodes.http5xx).
        // Of 503 the page only says that the service is unavailable, which
        // does not rule out that the write was carried out.
        if http.statusCode >= 500, effect == .writes { throw DriverError.writeOutcomeUnknownAfterServerError }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(http.statusCode) else {
            throw mapError(status: http.statusCode, json: json)
        }
        return json ?? [:]
    }

    /// DynamoDB's JSON-protocol error shape (verified against dynamodb-local):
    /// `{"__type": "com.amazonaws.dynamodb.v20120810#ResourceNotFoundException", "Message": "..."}`
    /// — `Message` is capitalized (unlike Qdrant's lowercase `status.error`).
    /// From 500 on the service failed, not the request, so there are no fields.
    ///
    /// The answer to a signature that does not match can quote the headers that
    /// were signed, and the session token is one of them. A message is shown,
    /// copied and kept in the history, so the token is taken out of it.
    private func mapError(status: Int, json: [String: Any]?) -> DriverError {
        let exceptionType = (json?["__type"] as? String)?.split(separator: "#").last.map(String.init)
        var message = (json?["Message"] as? String) ?? (json?["message"] as? String) ?? "HTTP \(status)"
        if let token = credentials.sessionToken, !token.isEmpty {
            message = message.replacingOccurrences(of: token, with: "…")
        }
        let label = exceptionType ?? "HTTP \(status)"
        var fields = ServerErrorFields()
        fields.code = exceptionType
        return .queryFailed(message: "\(label): \(message)", code: Int32(status), fields: status < 500 ? fields : nil)
    }

 // MARK: - ExecuteStatement

    /// Parsed ExecuteStatement page result. Marked `@unchecked Sendable` because
    /// the underlying JSON dictionary contains immutable `Any` values that cross
    /// the actor boundary.
    public struct DynamoDBPage: @unchecked Sendable {
        public let items: [[String: Any]]
        public let nextToken: String?
        public let consumedCapacity: Double?

        public init(items: [[String: Any]], nextToken: String?, consumedCapacity: Double?) {
            self.items = items
            self.nextToken = nextToken
            self.consumedCapacity = consumedCapacity
        }
    }

    /// One page. `limit` is the API's page-size cap ("max items to
    /// evaluate", distinct from a SQL LIMIT — see `PartiQLDialect.limitClause`);
    /// `nextToken` continues a previous page. `effect` is the statement's,
    /// which this client does not read.
    func executeStatement(
        _ statement: String, nextToken: String?, limit: Int?, effect: HTTPRequestEffect
    ) async throws -> DynamoDBPage {
        var body: [String: Any] = ["Statement": statement, "ReturnConsumedCapacity": "TOTAL"]
        if let nextToken { body["NextToken"] = nextToken }
        if let limit { body["Limit"] = limit }
        let json = try await send(target: "DynamoDB_20120810.ExecuteStatement", body: body, effect: effect)
        return DynamoDBPage(
            items: (json["Items"] as? [[String: Any]]) ?? [],
            nextToken: json["NextToken"] as? String,
            consumedCapacity: Self.capacityUnits(json)
        )
    }

    /// The units a request consumed, sent back when it asked for
    /// `ReturnConsumedCapacity`. Nil when the server left them out:
    /// dynamodb-local 3.3.2 reports them for Scan but not for
    /// ExecuteStatement.
    /// https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_ConsumedCapacity.html
    static func capacityUnits(_ response: [String: Any]) -> Double? {
        (response["ConsumedCapacity"] as? [String: Any])?["CapacityUnits"] as? Double
    }

    // MARK: - Native item API

    // Fallback for when IAM denies `dynamodb:PartiQL*` — see `DynamoDBConnection.runSelect`/`runWrite`.

    /// One Scan or Query page. `@unchecked Sendable` for the same reason as `DynamoDBPage`.
    struct ScanPage: @unchecked Sendable {
        let items: [[String: Any]]
        let lastEvaluatedKey: [String: Any]?
        let consumedCapacity: Double?
    }

    /// One page of a whole table; see `page`.
    func scan(table: String, limit: Int?, after previous: ScanPage?) async throws -> ScanPage {
        try await page(of: DynamoDBRead(table: table), limit: limit, after: previous)
    }

    /// One page. `limit` caps the items evaluated per request, like
    /// `executeStatement`'s; `after` continues from the previous page's
    /// `LastEvaluatedKey`.
    func page(of read: DynamoDBRead, limit: Int?, after previous: ScanPage?) async throws -> ScanPage {
        let request = try read.request()
        var body = request.body
        if let limit { body["Limit"] = limit }
        if let key = previous?.lastEvaluatedKey { body["ExclusiveStartKey"] = key }
        let json = try await send(target: "DynamoDB_20120810.\(request.operation.rawValue)", body: body, effect: .reads)
        return ScanPage(
            items: (json["Items"] as? [[String: Any]]) ?? [],
            lastEvaluatedKey: json["LastEvaluatedKey"] as? [String: Any],
            consumedCapacity: Self.capacityUnits(json)
        )
    }

    func nativeWrite(_ request: NativeWriteRequest) async throws {
        _ = try await send(target: request.operation.target, body: request.body, effect: .writes)
    }

    /// The partition-key name targeted by a native INSERT's
    /// `attribute_not_exists` condition. Returns `String` (Sendable) rather
    /// than the raw DescribeTable JSON, so it can cross into the connection actor.
    func partitionKeyName(of table: String) async throws -> String? {
        NativeWriteRequest.partitionKey(ofDescribedTable: try await describeTable(name: table))
    }

 // MARK: - Introspection

    func listTables() async throws -> [String] {
        var names: [String] = []
        var start: String?
        repeat {
            var body: [String: Any] = [:]
            if let start { body["ExclusiveStartTableName"] = start }
            let json = try await send(target: "DynamoDB_20120810.ListTables", body: body, effect: .reads)
            names += (json["TableNames"] as? [String]) ?? []
            start = json["LastEvaluatedTableName"] as? String
        } while start != nil
        return names
    }

    func describeTable(name: String) async throws -> [String: Any] {
        let json = try await send(target: "DynamoDB_20120810.DescribeTable", body: ["TableName": name], effect: .reads)
        guard let table = json["Table"] as? [String: Any] else {
            throw DriverError.queryFailed(message: "DescribeTable returned no Table for \(name)", code: nil)
        }
        return table
    }

    // MARK: - Partition query

    /// Returns `DynamoDBKeySchema` (Sendable) rather than the raw DescribeTable
    /// JSON, for the same reason as `partitionKeyName(of:)`.
    func keySchema(of table: String) async throws -> DynamoDBKeySchema {
        try DynamoDBPartitionQueryRequest.keySchema(describedTable: try await describeTable(name: table), name: table)
    }

    /// One `Query` call and its one page; never follows `LastEvaluatedKey`.
    /// https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_Query.html
    func query(_ request: DynamoDBQueryRequestBody) async throws -> DynamoDBQueryPage {
        let json = try await send(target: "DynamoDB_20120810.Query", body: request.body, effect: .reads)
        return try DynamoDBPartitionQueryRequest.page(json: json)
    }

    // MARK: - Item API as asked for

    /// One request with its body as it is. A write is never sent again: an
    /// UpdateItem can add to a number, and a condition that held the first
    /// time fails the second.
    func send(_ request: DynamoDBItemRequest) async throws -> DynamoDBItemResponse {
        let json = try await send(
            target: "DynamoDB_20120810.\(request.operation.rawValue)", body: request.body,
            effect: request.operation.writes ? .writes : .reads
        )
        return try DynamoDBItemResponse(request.operation, json: json)
    }

    func tableDetails(of table: String) async throws -> DynamoDBTableDetails {
        try DynamoDBPartitionQueryRequest.tableDetails(describedTable: try await describeTable(name: table), name: table)
    }

 /// Fail-fast check for `connect()` ("Test connection" expectation,
    /// same reasoning as `QdrantDriver.connect()`) — an HTTP client has no
    /// TCP-handshake-time failure the way Postgres/MySQL do, so a cheap real
    /// call is the only way to catch a bad host/region/credential early.
    func ping() async -> Bool {
        (try? await listTables()) != nil
    }
}
