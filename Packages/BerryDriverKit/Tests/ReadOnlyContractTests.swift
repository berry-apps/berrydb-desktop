import Foundation
import Testing

@testable import BerryDriverKit

@Suite("Read-only connection contract")
struct ReadOnlyContractTests {
    /// The card that replaces an automatic run shows this text, so it has to
    /// carry the server's own reason.
    @Test func readOnlyUnavailableCarriesTheReason() {
        let error = DriverError.readOnlyUnavailable("BEGIN refused by the pooler")
        let text = error.localizedDescription
        #expect(text.contains("BEGIN refused by the pooler"))
        #expect(text.contains("Read-only"))
    }

    /// Every shipped language has the wrapper; a missing entry would show the
    /// English key inside a Vietnamese card.
    @Test func readOnlyUnavailableIsTranslated() throws {
        let resources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources")
        for language in ["en", "vi"] {
            let strings = try String(
                contentsOf: resources.appendingPathComponent("\(language).lproj/Localizable.strings"), encoding: .utf8
            )
            #expect(strings.contains("\"Read-only mode unavailable: %@\" = "), "\(language).lproj has no entry")
        }
    }

    /// A connection that dropped, or a statement that was cancelled, while
    /// the read-only mode was being set up says nothing about whether the
    /// server can run read-only. Reported as `readOnlyUnavailable`, it would
    /// make the in-app assistant ask for an approval card and the MCP helper
    /// say that it could not open a read-only session.
    @Test func aLostConnectionOrACancelInTheSetupStaysWhatItIs() {
        guard case .connectionLost("PostgreSQL connection closed") = DriverError.readOnlySetupFailure(
            .connectionLost("PostgreSQL connection closed")
        ) else {
            Issue.record("\(DriverError.readOnlySetupFailure(.connectionLost("PostgreSQL connection closed")))")
            return
        }
        guard case .cancelled = DriverError.readOnlySetupFailure(.cancelled) else {
            Issue.record("\(DriverError.readOnlySetupFailure(.cancelled))")
            return
        }
    }

    /// Guard: every other failure of the setup is `readOnlyUnavailable`,
    /// carrying the failure's own words.
    @Test func anyOtherSetupFailureIsReadOnlyUnavailable() {
        let failures: [(DriverError, String)] = [
            (.queryFailed(message: "BEGIN refused in statement pooling mode", code: nil), "BEGIN refused in statement pooling mode"),
            (.notConnected, DriverError.notConnected.localizedDescription),
            (.connectionFailed("no route"), DriverError.connectionFailed("no route").localizedDescription),
        ]
        for (failure, detail) in failures {
            guard case .readOnlyUnavailable(detail) = DriverError.readOnlySetupFailure(failure) else {
                Issue.record("\(failure): \(DriverError.readOnlySetupFailure(failure))")
                continue
            }
        }
    }

    /// A connection opened through a session's SSH tunnel keeps the name it
    /// was given, so the server still lists it as the read-only connection.
    @Test func theApplicationNameSurvivesTheTunnelEndpoint() {
        let config = ConnectionConfig(
            driver: .postgres, name: "prod", host: "db.internal", port: 5432,
            username: "app", password: "secret", database: "shop", tlsMode: .verifyFull
        )
        let named = config.withApplicationName("BerryDB AI (read-only)")
        let tunneled = named.replacingEndpoint(host: "127.0.0.1", port: 61_000)

        #expect(config.applicationName == nil)
        #expect(named.applicationName == "BerryDB AI (read-only)")
        #expect(tunneled.applicationName == "BerryDB AI (read-only)")
        #expect(tunneled.host == "127.0.0.1")
        #expect(tunneled.port == 61_000)
    }

    /// A DynamoDB connection opened through an SSH tunnel still signs its
    /// requests: the tunnel swaps the endpoint, not the credentials or the
    /// region. Hosts beyond the tunnel are not carried over, since the tunnel
    /// reaches exactly one endpoint.
    @Test func theTunnelEndpointKeepsTheAWSCredentialsAndRegion() {
        let config = ConnectionConfig(
            driver: .dynamodb, name: "orders", filePath: nil, host: "dynamodb.internal", port: 8000,
            username: nil, password: nil, database: nil, tlsMode: .disable,
            caCertPath: nil, clientCertPath: nil, clientKeyPath: nil,
            ssh: SSHConfig(host: "bastion", username: "ops"),
            awsAccessKeyID: "AKIA", awsSecretAccessKey: "secret", awsSessionToken: "token", awsRegion: "ap-southeast-1",
            additionalHosts: ["dynamodb-2.internal:8000"], mongoReplicaSet: "rs0"
        )

        let tunneled = config.replacingEndpoint(host: "127.0.0.1", port: 61_001)

        #expect(tunneled.host == "127.0.0.1" && tunneled.port == 61_001 && tunneled.ssh == nil)
        #expect(tunneled.awsAccessKeyID == "AKIA")
        #expect(tunneled.awsSecretAccessKey == "secret")
        #expect(tunneled.awsSessionToken == "token")
        #expect(tunneled.awsRegion == "ap-southeast-1")
        #expect(tunneled.additionalHosts == nil && tunneled.mongoReplicaSet == nil)
    }

    /// Drivers that learn addresses from the server (a Mongo secondary naming
    /// its primary) must know the endpoint is a tunnel, and the MCP
    /// coordinator names the connection after the endpoint is swapped.
    @Test func theTunnelEndpointIsMarkedAndNamingKeepsTheMark() {
        let config = ConnectionConfig(
            driver: .mongodb, name: "rs", host: "mongo-2.internal", port: 27017,
            ssh: SSHConfig(host: "bastion", username: "ops")
        )

        let tunneled = config.replacingEndpoint(host: "127.0.0.1", port: 61_002)

        #expect(!config.throughSSHTunnel)
        #expect(tunneled.throughSSHTunnel)
        #expect(tunneled.withApplicationName("BerryDB MCP (read-only)").throughSSHTunnel)
    }

    @Test func theLongestMessageSurvivesEveryCopy() {
        var config = ConnectionConfig(driver: .mysql, name: "shop", host: "db.internal", port: 3306)
        config.longestMessage = 1_000
        for copy in [
            config.replacingEndpoint(host: "127.0.0.1", port: 61_004), config.withDatabase("other"),
            config.withApplicationName("BerryDB MCP (read-only)"), config.dialing(socketPath: "/tmp/s"),
            config.recognised(as: .withoutTLS),
        ] {
            #expect(copy.longestMessage == 1_000)
        }
    }

    /// A named mechanism that got lost with the endpoint would be negotiated
    /// through a tunnel, possibly down to a weaker one.
    @Test func theMongoSignInSettingsSurviveEveryCopy() {
        let config = ConnectionConfig(
            driver: .mongodb, name: "rs", host: "mongo.internal", port: 27017,
            ssh: SSHConfig(host: "bastion", username: "ops"),
            mongoAuthMechanism: "SCRAM-SHA-256", mongoAppName: "shop", mongoAuthDatabase: "admin"
        )
        for copy in [
            config.replacingEndpoint(host: "127.0.0.1", port: 61_003), config.withDatabase("other"),
            config.withApplicationName("BerryDB monitor"),
        ] {
            #expect(copy.mongoAuthMechanism == "SCRAM-SHA-256")
            #expect(copy.mongoAppName == "shop")
            #expect(copy.mongoAuthDatabase == "admin")
        }
    }

    @Test func namingAConnectionKeepsEveryOtherSetting() {
        let ssh = SSHConfig(host: "bastion", username: "ops")
        let config = ConnectionConfig(
            driver: .postgres, name: "prod", filePath: nil, host: "db", port: 6432,
            username: "app", password: "secret", database: "shop", tlsMode: .verifyCA,
            caCertPath: "/ca.pem", clientCertPath: "/client.pem", clientKeyPath: "/client.key", ssh: ssh,
            awsAccessKeyID: "AK", awsSecretAccessKey: "SK", awsSessionToken: "ST", awsRegion: "eu-west-1",
            additionalHosts: ["db2:6432"], mongoReplicaSet: "rs0",
            mongoAuthMechanism: "SCRAM-SHA-256", mongoAppName: "shop", elasticsearchAPIKey: "key"
        )

        let named = config.withApplicationName("BerryDB AI (read-only)")

        #expect(named.driver == config.driver && named.name == config.name && named.filePath == config.filePath)
        #expect(named.host == "db" && named.port == 6432 && named.username == "app")
        #expect(named.password == "secret" && named.database == "shop" && named.tlsMode == .verifyCA)
        #expect(named.caCertPath == "/ca.pem" && named.clientCertPath == "/client.pem" && named.clientKeyPath == "/client.key")
        #expect(named.ssh?.host == "bastion" && named.ssh?.username == "ops")
        #expect(named.awsAccessKeyID == "AK" && named.awsSecretAccessKey == "SK")
        #expect(named.awsSessionToken == "ST" && named.awsRegion == "eu-west-1")
        #expect(named.additionalHosts == ["db2:6432"] && named.mongoReplicaSet == "rs0")
        #expect(named.mongoAuthMechanism == "SCRAM-SHA-256" && named.mongoAppName == "shop")
        #expect(named.elasticsearchAPIKey == "key")
    }
}

/// A connection with only the unparameterized read-only call, as several
/// test doubles are.
private actor UnparameterizedConnection: ReadOnlyExecuting {
    nonisolated let id = UUID()
    private(set) var ran: [String] = []

    func prepareReadOnly() async throws {}

    nonisolated func executeReadOnly(_ sql: String, timeout: Duration) -> AsyncThrowingStream<ResultEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await self.record(sql)
                continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: .zero)))
                continuation.finish()
            }
        }
    }

    private func record(_ sql: String) { ran.append(sql) }
    nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> { .init { $0.finish() } }
    nonisolated func cancelCurrentQuery() {}
    func setDatabase(_ name: String) async throws {}
    nonisolated var introspector: any Introspector { fatalError("unused") }
    func ping() async -> Bool { true }
    func close() async {}
}

extension ReadOnlyContractTests {
    @Test func noParametersForwardToTheUnparameterizedRun() async throws {
        let connection = UnparameterizedConnection()
        for try await _ in connection.executeReadOnly("SELECT 1", parameters: [], timeout: .seconds(1)) {}
        #expect(await connection.ran == ["SELECT 1"])
    }

    /// A connection that cannot bind must never run the text with its
    /// placeholders unbound, which SQLite reads as NULL
    /// (https://www.sqlite.org/c3ref/bind_blob.html).
    @Test func parametersOnAConnectionThatCannotBindRunNothing() async {
        let connection = UnparameterizedConnection()
        let error = await #expect(throws: DriverError.self) {
            for try await _ in connection.executeReadOnly("SELECT ?", parameters: [.int(1)], timeout: .seconds(1)) {}
        }
        guard case .unsupported? = error else {
            Issue.record("expected unsupported, got \(String(describing: error))")
            return
        }
        #expect(await connection.ran.isEmpty)
    }
}
