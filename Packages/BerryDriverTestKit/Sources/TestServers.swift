import Foundation

/// Test server coordinates parsed from env vars so conformance suites can run
/// against real servers locally and in CI, and skip cleanly when absent
///
///
/// Format: `HOST:PORT:USER:PASSWORD[:DATABASE]`
public struct TestServer: Sendable, CustomStringConvertible {
    public let host: String
    public let port: Int
    public let username: String
    public let password: String
    public let database: String?
    /// The environment variable the coordinates were read from, e.g.
    /// `BERRYDB_TEST_MARIADB`. A suite that runs on several servers of one
    /// driver tells them apart by it, and `withKnownIssue(when:)` can match
    /// the one server a known issue belongs to.
    public let label: String

    /// Swift Testing names each case of a parameterized test after its
    /// argument's description, so a log line carries the variable, and with
    /// it the engine, instead of the coordinates and their password, as in
    /// `Test case passing 1 argument server → BERRYDB_TEST_MARIADB`, observed
    /// in `swift test` output.
    public var description: String { label }

    public static func fromEnv(
        _ variable: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> TestServer? {
        guard let raw = environment[variable] else { return nil }
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 4, let port = Int(parts[1]) else { return nil }
        return TestServer(
            host: parts[0],
            port: port,
            username: parts[2],
            password: parts[3],
            database: parts.count >= 5 ? parts[4] : nil,
            label: variable
        )
    }

    /// The servers of `variables` that are set, in the order given, for
    /// `@Test(arguments:)`. An unset variable leaves its server out instead of
    /// skipping the whole suite, so the suite still runs on the others.
    public static func family(
        _ variables: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [TestServer] {
        variables.compactMap { fromEnv($0, environment: environment) }
    }

    public static let postgres = fromEnv("BERRYDB_TEST_POSTGRES")
    public static let mysql = fromEnv("BERRYDB_TEST_MYSQL")
    public static let mariadb = fromEnv("BERRYDB_TEST_MARIADB")
    /// Every server the MySQL driver is tested against: MySQL and MariaDB
    /// speak the same protocol and differ in SQL and system variables, and
    /// both change behaviour between releases. The baseline release
    /// of each comes first, then the newest: the MySQL long-term support
    /// release, the MySQL innovation release and the newest MariaDB
    /// (services `mysql97`, `mysql2610` and `mariadb131` of
    /// `Tests/docker/compose.yml`).
    public static let mysqlFamily = family([
        "BERRYDB_TEST_MYSQL", "BERRYDB_TEST_MARIADB",
        "BERRYDB_TEST_MYSQL97", "BERRYDB_TEST_MYSQL2610", "BERRYDB_TEST_MARIADB131",
    ])
    /// The baseline PostgreSQL release, then the newest.
    public static let postgresFamily = family(["BERRYDB_TEST_POSTGRES", "BERRYDB_TEST_POSTGRES19"])
    public static let sqlServer = fromEnv("BERRYDB_TEST_SQLSERVER")
    /// The baseline SQL Server release, then the newest.
    public static let sqlServerFamily = family(["BERRYDB_TEST_SQLSERVER", "BERRYDB_TEST_MSSQL2025"])
    public static let ssh = fromEnv("BERRYDB_TEST_SSH")
    /// The public-key bastions of `Tests/docker/compose.yml`, which accept
    /// only the BerryTunnel key fixtures, so the password field is empty.
    /// `sshKeys` offers the fixed ed25519, ECDSA and RSA host keys,
    /// `sshECDSAHost` only the ECDSA one, `sshRSAHost` only the RSA one.
    /// `sshKeys` also reaches the echo server `ssh-rekey-echo` on port 7000,
    /// without the key exchanges `sshRekey` starts.
    public static let sshKeys = fromEnv("BERRYDB_TEST_SSH_KEYS")
    public static let sshECDSAHost = fromEnv("BERRYDB_TEST_SSH_ECDSA_HOST")
    public static let sshRSAHost = fromEnv("BERRYDB_TEST_SSH_RSA_HOST")
    /// The jump host of the route `ssh-jump-edge`, `ssh-jump-inner`,
    /// `ssh-jump-target` of `Tests/docker/compose.yml`, the only server of
    /// the route published; the others are reached through it by service
    /// name.
    public static let sshJump = fromEnv("BERRYDB_TEST_SSH_JUMP")
    /// The bastion `ssh-rekey` of `Tests/docker/compose.yml`, which starts a
    /// key exchange every few megabytes either way and reaches the echo
    /// server `ssh-rekey-echo` on port 7000. Public-key only, like `sshKeys`.
    public static let sshRekey = fromEnv("BERRYDB_TEST_SSH_REKEY")
    /// The bastion `ssh-old-openssh` of `Tests/docker/compose.yml`, an sshd
    /// older than OpenSSH 7.2 that accepts an RSA key's sign-in only with
    /// a SHA-1 `ssh-rsa` signature and offers only the fixed RSA host key.
    /// Public-key only, like `sshKeys`; its own sshd listens on port 22.
    public static let sshOldOpenSSH = fromEnv("BERRYDB_TEST_SSH_OLD_OPENSSH")
    /// The server `ssh-codes` of `Tests/docker/compose.yml`, which wants a
    /// key and then the password as the answer to a question.
    public static let sshCodes = fromEnv("BERRYDB_TEST_SSH_CODES")
    /// Mongo has real user/password SCRAM auth (unlike Qdrant's API-key-only
    /// shape), so it reuses this general `host:port:user:pass:database`
    /// shape rather than a narrower type — same as Postgres/MySQL
 /// `database` doubles as the SCRAM
    /// authSource (see `Tests/docker/compose.yml`'s `mongo` service comment).
    public static let mongo = fromEnv("BERRYDB_TEST_MONGO")
    /// The baseline MongoDB release, then the newest.
    public static let mongoFamily = family(["BERRYDB_TEST_MONGO", "BERRYDB_TEST_MONGO9"])
}

/// Replica-set seed(s) for the v1 multi-seed/primary-discovery conformance
/// suite — separate from `TestServer.mongo`
/// because this target has no auth (`Tests/docker/compose.yml`'s `mongo-rs`
/// service) and needs a *list* of seeds rather than one host/port.
///
/// Format: `host1:port1[,host2:port2...]`
public struct MongoReplicaSetTestServer: Sendable {
    /// "host:port" entries — the first is the primary seed.
    public let hosts: [String]

    public static func fromEnv(_ variable: String) -> MongoReplicaSetTestServer? {
        guard let raw = ProcessInfo.processInfo.environment[variable] else { return nil }
        let hosts = raw.split(separator: ",").map(String.init).filter { !$0.isEmpty }
        guard !hosts.isEmpty else { return nil }
        return MongoReplicaSetTestServer(hosts: hosts)
    }

    /// Fixed to match the replica set name `mongo-rs` self-initiates with in
    /// `Tests/docker/compose.yml` — no reason to also thread this through the
    /// env var.
    public static let replicaSetName = "berryrs"

    public static let mongoReplicaSet = fromEnv("BERRYDB_TEST_MONGO_RS")
}

/// Qdrant has no user/password — API key only — so
/// it gets its own narrower coordinate shape instead of reusing `TestServer`.
///
/// Format: `HOST:PORT`
public struct QdrantTestServer: Sendable, CustomStringConvertible {
    public let host: String
    public let port: Int
    /// The environment variable the coordinates were read from, as
    /// `TestServer.label`.
    public let label: String

    /// Names each case of a parameterized test after the variable, as
    /// `TestServer.description` does.
    public var description: String { label }

    public static func fromEnv(
        _ variable: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> QdrantTestServer? {
        guard let raw = environment[variable] else { return nil }
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, let port = Int(parts[1]) else { return nil }
        return QdrantTestServer(host: parts[0], port: port, label: variable)
    }

    /// The servers of `variables` that are set, in the order given, as
    /// `TestServer.family`.
    public static func family(
        _ variables: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [QdrantTestServer] {
        variables.compactMap { fromEnv($0, environment: environment) }
    }

    public static let qdrant = fromEnv("BERRYDB_TEST_QDRANT")
    /// The baseline release, then the newest.
    public static let qdrantFamily = family(["BERRYDB_TEST_QDRANT", "BERRYDB_TEST_QDRANT120"])
}

/// dynamodb-local accepts any non-empty SigV4 access key/secret (no real AWS
/// account needed) — same narrower shape as
/// `QdrantTestServer`, just `host:port`.
///
/// Format: `HOST:PORT`
public struct DynamoDBTestServer: Sendable {
    public let host: String
    public let port: Int

    public static func fromEnv(_ variable: String) -> DynamoDBTestServer? {
        guard let raw = ProcessInfo.processInfo.environment[variable] else { return nil }
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, let port = Int(parts[1]) else { return nil }
        return DynamoDBTestServer(host: parts[0], port: port)
    }

    public static let dynamodb = fromEnv("BERRYDB_TEST_DYNAMODB")
}

/// Redis/Valkey conformance target (Phase 0 spike) — no
/// auth needed for a local conformance container, same narrower shape as
/// `QdrantTestServer`/`DynamoDBTestServer`.
///
/// Format: `HOST:PORT`
public struct RedisTestServer: Sendable {
    public let host: String
    public let port: Int

    public static func fromEnv(_ variable: String) -> RedisTestServer? {
        guard let raw = ProcessInfo.processInfo.environment[variable] else { return nil }
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, let port = Int(parts[1]) else { return nil }
        return RedisTestServer(host: parts[0], port: port)
    }

    public static let redis = fromEnv("BERRYDB_TEST_REDIS")
    /// For tests that make the server refuse every other client.
    public static let redisBusy = fromEnv("BERRYDB_TEST_REDIS_BUSY")
}

/// Elasticsearch conformance target — no auth needed
/// for a local conformance container (`xpack.security.enabled=false`, same
/// as the `qdrant`/`mongo` no-auth conformance containers), same narrower
/// shape as `QdrantTestServer`/`DynamoDBTestServer`/`RedisTestServer`.
///
/// Format: `HOST:PORT`
public struct ElasticsearchTestServer: Sendable, CustomStringConvertible {
    public let host: String
    public let port: Int
    /// The environment variable the coordinates were read from, as
    /// `TestServer.label`.
    public let label: String

    /// Names each case of a parameterized test after the variable, as
    /// `TestServer.description` does.
    public var description: String { label }

    public static func fromEnv(
        _ variable: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ElasticsearchTestServer? {
        guard let raw = environment[variable] else { return nil }
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, let port = Int(parts[1]) else { return nil }
        return ElasticsearchTestServer(host: parts[0], port: port, label: variable)
    }

    /// The servers of `variables` that are set, in the order given, as
    /// `TestServer.family`.
    public static func family(
        _ variables: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [ElasticsearchTestServer] {
        variables.compactMap { fromEnv($0, environment: environment) }
    }

    public static let elasticsearch = fromEnv("BERRYDB_TEST_ELASTICSEARCH")
    /// The baseline release, then the newest.
    public static let elasticsearchFamily = family(["BERRYDB_TEST_ELASTICSEARCH", "BERRYDB_TEST_ELASTICSEARCH96"])
}

/// Self-hosted libSQL / sqld conformance target parsed from `BERRYDB_TEST_LIBSQL`.
///
/// Format: `HOST:PORT[:TOKEN]`
public struct LibSQLTestServer: Sendable {
    public let host: String
    public let port: Int
    public let authToken: String?

    public static func fromEnv(_ variable: String) -> LibSQLTestServer? {
        guard let raw = ProcessInfo.processInfo.environment[variable] else { return nil }
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, let port = Int(parts[1]) else { return nil }
        let token = parts.count >= 3 && !parts[2].isEmpty ? parts[2] : nil
        return LibSQLTestServer(host: parts[0], port: port, authToken: token)
    }

    public static let libsql = fromEnv("BERRYDB_TEST_LIBSQL")
}
