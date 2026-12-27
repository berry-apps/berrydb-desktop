import Foundation
import os

/// TLS behaviour for network drivers.
public enum TLSMode: String, Sendable, CaseIterable, Codable {
    /// Plaintext only.
    case disable
    /// Try TLS without certificate verification; fall back to plaintext
    /// when the server has no TLS (libpq sslmode=prefer semantics). Default.
    case prefer
    /// TLS required, certificate NOT verified.
    case require
    /// TLS required and the certificate chain verified against a custom CA
    /// file, but the server hostname is NOT checked — for databases with a
    /// private CA reached by IP (libpq sslmode=verify-ca). See `tlsRefusal`.
    case verifyCA
    /// TLS required and the certificate chain + hostname fully verified.
    case verifyFull

    /// Whether this mode validates the server certificate (and therefore honors
    /// a custom CA file). `prefer`/`require` encrypt without verifying.
    public var verifiesCertificate: Bool {
        self == .verifyCA || self == .verifyFull
    }

    /// Whether `driver` signs in under this mode only to a server that has
    /// shown a certificate it trusts. PostgreSQL and MySQL take the two
    /// modes in the middle as libpq does, and SQL Server checks no
    /// certificate there. The other drivers check it whenever they use TLS,
    /// and MongoDB, the only one of them that goes on without TLS under
    /// `prefer`, then does not sign in over a network.
    public func checksServer(on driver: DriverID) -> Bool {
        switch self {
        case .disable: return false
        case .verifyCA, .verifyFull: return true
        case .prefer, .require: return driver != .postgres && driver != .mysql && driver != .sqlserver
        }
    }
}

extension TLSMode {
    /// What a MongoDB connection under `prefer` says when it has an account
    /// and the server does not speak TLS.
    public static var noSignInWithoutTLSMessage: String {
        String(
            localized: "The server does not offer TLS, so BerryDB did not sign in: others on the network could read what is sent. To connect without encryption all the same, set the TLS mode of the connection to “Off”.",
            bundle: driverKitModuleBundle
        )
    }

    /// The same finding through an SSH tunnel, whose local end closes the
    /// same way when the SSH server cannot reach the database server. It
    /// does not advise a change of the TLS mode: a host that is not
    /// reachable is no reason to give up encryption.
    public static var closedHandshakeThroughTunnelMessage: String {
        String(
            localized: "The server closed the TLS handshake. It may not offer TLS, or the SSH server could not reach it.",
            bundle: driverKitModuleBundle
        )
    }

    /// What a connection whose mode needs TLS says about a server that does
    /// not speak it, for a driver that finds this out itself.
    public static var serverWithoutTLSMessage: String {
        String(
            localized: "The server does not offer TLS, and this connection requires it. To connect without encryption, change the TLS mode of the connection.",
            bundle: driverKitModuleBundle
        )
    }
}

/// SSH tunnel parameters. Secrets (password/passphrase) live in RAM
/// only, same rule as the database password.
public struct SSHConfig: Sendable {
    public let host: String
    public let port: Int
    public let username: String
    public let password: String?
    /// OpenSSH private key file path; when set it wins over password auth.
    public let privateKeyPath: String?
    public let keyPassphrase: String?
    /// The servers the tunnel passes through before `host`, as OpenSSH's
    /// `ProxyJump` does: the first is reached from this machine, each next
    /// one through the one before it, and `host` through the last. Empty
    /// connects to `host` directly.
    public let jumpHosts: [SSHJumpHost]
    /// Trust a server of the route the first time it is seen, without asking.
    /// A changed key is asked about all the same.
    public let acceptsNewHostKeys: Bool
    /// A host of the person's OpenSSH configuration that this connection is
    /// linked to. An empty `host` or `username`, a `port` of 0, no key and no
    /// jump hosts then stand for what the file says at each sign-in; a value
    /// that is set counts in its place.
    public let configHost: String?
    /// The fingerprint of a key in the person's ssh-agent, as `ssh-add -l`
    /// prints it. When set it wins over a private key file and a password.
    public let agentKey: String?
    /// The socket of the agent `agentKey` is in, nil for the one of this
    /// login.
    public let agentSocket: String?
    /// Files with OpenSSH certificates. The first that belongs to the key is
    /// signed in with, and the key is not used without one.
    public let certificatePaths: [String]
    /// The key was found under one of the names ssh tries where nothing names
    /// a key. A server that refuses it can ask for a password instead.
    public let isUsualKey: Bool
    /// "user@host:port" that `password` was saved for. Read only with a
    /// `configHost`, whose server the file decides: the password is sent to
    /// no other server, and to none where this is nil.
    public let passwordServer: String?

    public init(
        host: String,
        port: Int = 22,
        username: String,
        password: String? = nil,
        privateKeyPath: String? = nil,
        keyPassphrase: String? = nil,
        jumpHosts: [SSHJumpHost] = [],
        acceptsNewHostKeys: Bool = false,
        configHost: String? = nil,
        agentKey: String? = nil,
        agentSocket: String? = nil,
        certificatePaths: [String] = [],
        isUsualKey: Bool = false,
        passwordServer: String? = nil
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.privateKeyPath = privateKeyPath
        self.keyPassphrase = keyPassphrase
        self.jumpHosts = jumpHosts
        self.passwordServer = passwordServer
        self.acceptsNewHostKeys = acceptsNewHostKeys
        self.configHost = configHost
        self.agentKey = agentKey
        self.agentSocket = agentSocket
        self.certificatePaths = certificatePaths
        self.isUsualKey = isUsualKey
    }
}

/// One server of `SSHConfig.jumpHosts`, signed in to on its own: a private
/// key wins over a password, as for `SSHConfig.host`.
public struct SSHJumpHost: Sendable {
    public let host: String
    public let port: Int
    public let username: String
    public let password: String?
    public let privateKeyPath: String?
    public let keyPassphrase: String?
    /// As in `SSHConfig`.
    public let agentKey: String?
    public let agentSocket: String?
    public let certificatePaths: [String]
    public let isUsualKey: Bool

    public init(
        host: String,
        port: Int = 22,
        username: String,
        password: String? = nil,
        privateKeyPath: String? = nil,
        keyPassphrase: String? = nil,
        agentKey: String? = nil,
        agentSocket: String? = nil,
        certificatePaths: [String] = [],
        isUsualKey: Bool = false
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.privateKeyPath = privateKeyPath
        self.keyPassphrase = keyPassphrase
        self.agentKey = agentKey
        self.agentSocket = agentSocket
        self.certificatePaths = certificatePaths
        self.isUsualKey = isUsualKey
    }
}

/// Configuration for one connection. Secrets (password/passphrase) live in RAM
/// only — never persist this struct with secrets.
public struct ConnectionConfig: Sendable {
    public let driver: DriverID
    public let name: String

    /// SQLite: file path.
    public let filePath: String?

    /// Network drivers (M1+).
    public let host: String?
    public let port: Int?
    public let username: String?
    /// See `changePassword(to:)`.
    public var password: String? { livePassword.withLock { $0 } }
    private var livePassword: LivePassword
    public let database: String?
    public private(set) var tlsMode: TLSMode
    /// The profile's stored mode is none this version knows. `tlsMode` is
    /// then the strictest one, and `checkTLSChoice()` refuses to connect.
    public var hasUnknownTLSMode = false
    /// How the connection stands to its server in the "Automatic" setting,
    /// where `tlsMode` follows from it (`recognised(as:)`). Nil for a TLS mode
    /// chosen by hand.
    public var recognition: ServerRecognition?
    /// The address of the connection asks for encryption, so a server without
    /// it is a question wherever it is.
    public var asksForTLS = false
    /// The longest message taken from a PostgreSQL, MySQL or MariaDB server,
    /// in bytes; nil takes any the driver can hold. A longer one, which is a
    /// row with a very long value, fails its statement and ends the connection
    /// once the length is read, before the rest is.
    public var longestMessage: Int?
    /// How long a close over TLS waits for the server's own close_notify; nil
    /// leaves the time to the library. A server that is still sending the row
    /// `longestMessage` refused does not answer, and what comes behind the
    /// statement waits for the close. The close_notify of the app is sent
    /// before the wait begins (`NIOSSLHandler.closeAll`, swift-nio-ssl
    /// 2.37.2), so the time is only for the answer to an ordinary close.
    public var longestTLSClose: Duration? { longestMessage == nil ? nil : .milliseconds(100) }
    /// Custom CA certificate (PEM) used to verify the server when `tlsMode`
 /// verifies the certificate — for self-signed or private-CA servers.
    public private(set) var caCertPath: String?
 /// Client certificate + key (PEM) for mutual TLS. Paths, not
    /// secrets; encrypted client keys aren't supported yet.
    public let clientCertPath: String?
    public let clientKeyPath: String?
    public let ssh: SSHConfig?

 /// AWS SigV4 credentials — DynamoDB only. A new
    /// secret shape (not user/password): access key + secret key + optional
    /// session token, scoped to a region instead of host:port.
    public let awsAccessKeyID: String?
    public let awsSecretAccessKey: String?
    public let awsSessionToken: String?
    public let awsRegion: String?

    /// Mongo replica-set seed members beyond the first (`host`/`port` stay
    /// the primary seed for backward compat — every other driver keeps
    /// reading only those two fields and ignores this one). Each entry is
    /// `"host:port"`. v1 scope: seeds are tried in order to find the
    /// primary at connect time; no background topology monitoring, no
    /// automatic reconnect if the primary changes mid-session
 ///
    public let additionalHosts: [String]?
    /// `replicaSet=<name>` — verified defensively against the connected
    /// primary's own `hello` `setName` at connect time (mismatch is a hard
 /// connect error). `nil` skips the check.
    public let mongoReplicaSet: String?
    /// The mechanism a MongoDB connection must sign in with, by its
    /// `MongoAuthMechanism` name. Nil negotiates one with the server. Text,
    /// not the enum: a name this build does not know has to reach the
    /// driver and fail there instead of turning into nil.
    public let mongoAuthMechanism: String?
    /// The application name of a MongoDB connection string (`appName`),
    /// which the server logs. It wins over `applicationName`: Azure Cosmos
    /// DB asks for the value of its connection string unchanged
    /// (https://learn.microsoft.com/en-us/azure/cosmos-db/mongodb/connect-account#driver-requirements).
    public let mongoAppName: String?
    /// The database that holds the account of a MongoDB connection
    /// (`authSource`), `database` being the one it works in. Nil takes
    /// `database`, else "admin", as a connection string without `authSource`
    /// does
    /// (https://www.mongodb.com/docs/manual/reference/connection-string-options/#mongodb-urioption-urioption.authSource).
    public let mongoAuthDatabase: String?

    /// Elasticsearch only — a real auth-mode field, not another
 /// `password`-reuse hack like Qdrant's API key:
    /// self-hosted clusters default to Basic auth (`username`/`password`,
    /// already above), while Elastic Cloud/Serverless recommends or requires
    /// API keys. When set, this wins over `username`/`password` for the
    /// `Authorization` header; when `nil`, `username`/`password` are used.
    public let elasticsearchAPIKey: String?
    /// The name the server lists the connection under, sent at connect where
    /// the driver can: Postgres takes it as the `application_name` startup
    /// parameter and shows it in `pg_stat_activity`
    /// (https://www.postgresql.org/docs/current/runtime-config-logging.html#GUC-APPLICATION-NAME),
    /// SQL Server as the program name, and MongoDB as the client's
    /// application name when `mongoAppName` is nil. The MySQL driver puts it
    /// in a comment before each statement, except `mainApplicationName`.
    /// Nil leaves the driver's default. Other drivers ignore it.
    public let applicationName: String?
    /// The name of the connection the user's own statements run on.
    public static let mainApplicationName = "BerryDB"
    /// True when `host`/`port` are the local end of an SSH tunnel (set by
    /// `replacingEndpoint`). A driver that learns other addresses from the
    /// server, such as a Mongo secondary naming its primary, must not dial
    /// them: they resolve on the far side of the tunnel, not on this machine.
    public let throughSSHTunnel: Bool
    /// The profile's own host when `host` is the local end of an SSH tunnel
    /// (set by `replacingEndpoint`), nil on a direct connection. The server
    /// certificate names that host, not 127.0.0.1, so a driver sends it as
    /// the TLS server name and checks the certificate against it while still
    /// dialing the tunnel. libpq does the same when given both PGHOST and
    /// PGHOSTADDR (https://www.postgresql.org/docs/current/libpq-connect.html#LIBPQ-CONNECT-HOSTADDR).
    public let tlsServerName: String?
    /// The profile's own port when `port` is the local end of an SSH tunnel
    /// (set by `replacingEndpoint`), nil on a direct connection or when the
    /// profile has no port. A driver that names the server in the request
    /// itself, as DynamoDB does in its signed `Host` header, needs the port
    /// the tunnel forwards to, not the local one.
    public let tunnelTargetPort: Int?
    /// The Unix domain socket the SSH tunnel listens on (set by
    /// `replacingEndpoint`), or the one that leads straight to the server
    /// (`dialing(socketPath:)`). The drivers
    /// on SwiftNIO SSL dial it instead of `host`/`port`: SwiftNIO SSL
    /// 2.37.2 accepts a certificate whose IP addresses include the address
    /// the socket is connected to, whatever the server name
    /// (IdentityVerification.swift, `validIdentityForService`), and through
    /// a TCP tunnel that address is 127.0.0.1, so a trusted certificate for
    /// 127.0.0.1 would pass for any profile host. On a direct connection it
    /// is the address the name was resolved to, which nobody typed. A Unix
    /// socket has no IP address to match. No swift-nio-ssl release up to
    /// 2.39.1 skips the IP match when a DNS server name is set; once one does
    /// and the drivers depend on it, a TCP port is enough and this socket can
    /// go. Where the driver dials nothing else, the tunnel opens no port
    /// (`needsTunnelPort`).
    public private(set) var tunnelSocketPath: String?
    /// Every statement on the connection must run in a mode where the server
    /// refuses writes, on the engines of `DriverID.enforcesReadOnlyMode`. A
    /// driver that cannot set the mode does not connect. Kept by every copy
    /// of the configuration, so a side connection and a reconnect have it too.
    public var isReadOnly: Bool

    public init(
        driver: DriverID,
        name: String,
        filePath: String? = nil,
        host: String? = nil,
        port: Int? = nil,
        username: String? = nil,
        password: String? = nil,
        database: String? = nil,
        tlsMode: TLSMode = .prefer,
        caCertPath: String? = nil,
        clientCertPath: String? = nil,
        clientKeyPath: String? = nil,
        ssh: SSHConfig? = nil,
        awsAccessKeyID: String? = nil,
        awsSecretAccessKey: String? = nil,
        awsSessionToken: String? = nil,
        awsRegion: String? = nil,
        additionalHosts: [String]? = nil,
        mongoReplicaSet: String? = nil,
        mongoAuthMechanism: String? = nil,
        mongoAppName: String? = nil,
        mongoAuthDatabase: String? = nil,
        elasticsearchAPIKey: String? = nil,
        applicationName: String? = nil,
        throughSSHTunnel: Bool = false,
        tlsServerName: String? = nil,
        tunnelTargetPort: Int? = nil,
        tunnelSocketPath: String? = nil,
        isReadOnly: Bool = false
    ) {
        self.driver = driver
        self.name = name
        self.filePath = filePath
        self.host = host
        self.port = port
        self.username = username
        self.livePassword = LivePassword(initialState: password)
        self.database = database
        self.tlsMode = tlsMode
        // An empty path is no CA file. The drivers would otherwise load
        // trust roots from "" and fail, while the client tools would fall
        // back to the system roots; one normalization keeps both the same.
        self.caCertPath = caCertPath?.isEmpty == true ? nil : caCertPath
        self.clientCertPath = clientCertPath
        self.clientKeyPath = clientKeyPath
        self.ssh = ssh
        self.awsAccessKeyID = awsAccessKeyID
        self.awsSecretAccessKey = awsSecretAccessKey
        self.awsSessionToken = awsSessionToken
        self.awsRegion = awsRegion
        self.additionalHosts = additionalHosts
        self.mongoReplicaSet = mongoReplicaSet
        self.mongoAuthMechanism = mongoAuthMechanism
        self.mongoAppName = mongoAppName
        self.mongoAuthDatabase = mongoAuthDatabase
        self.elasticsearchAPIKey = elasticsearchAPIKey
        self.applicationName = applicationName
        self.throughSSHTunnel = throughSSHTunnel
        self.tlsServerName = tlsServerName
        self.tunnelTargetPort = tunnelTargetPort
        self.tunnelSocketPath = tunnelSocketPath
        self.isReadOnly = isReadOnly
    }

    /// Whether the certificate must name `host` where SwiftNIO SSL does the
    /// check on a direct connection, so that the driver needs a socket
    /// without an address (`tunnelSocketPath`). A host typed as an address
    /// needs none: the socket is connected to that very address. Nor does
    /// `localhost`, which macOS resolves to this Mac alone (/etc/hosts), so
    /// that a certificate for 127.0.0.1 or ::1 stands for it.
    ///
    /// Only roots of its own make SwiftNIO SSL compare addresses at all.
    /// Without them macOS checks the certificate against the name
    /// (SecurityFrameworkCertificateVerification.swift in 2.37.2). They come
    /// from a CA file, which the three drivers set as trust roots under this
    /// same condition, or from what is remembered of the server. PostgreSQL
    /// checks a remembered server itself.
    public var needsSocketWithoutAddress: Bool {
        guard ssh == nil, !throughSSHTunnel, tunnelSocketPath == nil else { return false }
        guard let host, !host.isEmpty, host != "localhost", !Self.isIPAddress(host) else { return false }
        if let check = trustedCertificates.libraryCheck {
            return [.mysql, .redis].contains(driver) && !check.addsSystemRoots && check.name != nil
        }
        guard tlsMode.verifiesCertificate, caCertPath != nil else { return false }
        switch driver {
        case .postgres, .mysql: return tlsMode == .verifyFull
        // Checks the name in every mode.
        case .redis: return true
        default: return false
        }
    }

    /// `error` of a driver on SwiftNIO SSL, or what to do where the
    /// certificate names another host (`failedToValidateHostname`).
    public func explainingCertificateName(_ error: any Error) -> any Error {
        guard let name = certificateHostName, String(describing: error).contains("failedToValidateHostname") else {
            return error
        }
        return DriverError.connectionFailed(String(
            localized: "The certificate of the server does not name “\(name)”. Enter the host as the certificate names it. If it lists only an address, enter that address.",
            bundle: driverKitModuleBundle
        ))
    }

    /// Copy of this config whose driver dials the socket at `socketPath`,
    /// which leads to `host`; everything else is the same.
    public func dialing(socketPath: String) -> ConnectionConfig {
        var copy = self
        copy.tunnelSocketPath = socketPath
        return copy
    }

    /// The name the server certificate is checked against: the profile's own
    /// host, also when the connection dials an SSH tunnel.
    public var certificateHostName: String? {
        tlsServerName ?? host
    }

    /// The server name a driver built on SwiftNIO SSL passes to
    /// `NIOSSLClientHandler`, which sends it as SNI and checks the
    /// certificate against it. An IP address gives nil: SwiftNIO SSL refuses
    /// one as a server name (`cannotUseIPAddressInSNI`) and then matches the
    /// certificate's IP addresses against the address the socket is
    /// connected to (swift-nio-ssl 2.37.2, NIOSSLClientHandler.swift and
    /// IdentityVerification.swift). Through an SSH tunnel that address is
    /// 127.0.0.1, or a Unix socket address when the driver dials
    /// `tunnelSocketPath`. Neither is the profile's IP address: over the
    /// port a certificate listing 127.0.0.1 would pass for any server, over
    /// the socket none could. So when the driver checks the host name of an
    /// IP host through a tunnel this throws a clear error instead.
    /// SwiftNIO SSL compares a certificate's IP addresses with the socket
    /// address even when a name is set, which is why the drivers dial
    /// `tunnelSocketPath` through a tunnel, and why checking a name through
    /// a tunnel without that socket throws instead of falling back to the
    /// TCP port.
    public func sniServerName(checksHostName: Bool) throws -> String? {
        guard let name = certificateHostName, !name.isEmpty else { return nil }
        guard Self.isIPAddress(name) else {
            if checksHostName && throughSSHTunnel && tunnelSocketPath == nil {
                throw DriverError.connectionFailed(
                    "TLS through an SSH tunnel needs the tunnel's Unix domain socket: over its TCP port "
                        + "a certificate for 127.0.0.1 would pass for \(name)."
                )
            }
            return name
        }
        if checksHostName && throughSSHTunnel {
            throw DriverError.connectionFailed(
                "TLS through an SSH tunnel needs the server's DNS name as the host, not the IP address "
                    + "\(name): the certificate's addresses are compared with the tunnel's local end, never with \(name)."
            )
        }
        return nil
    }

    /// Why no connection is made with this TLS mode, nil when it can be. It
    /// is the one rule for the drivers, the client tools and the connection
    /// sheet. A nil `mode` stands for a stored one that is not known.
    ///
    /// `verifyCA` accepts a certificate for any name, so it says which
    /// server answers only where the authority is the person's own: the
    /// authorities of the system give a certificate to everyone who has a
    /// domain
    /// (https://www.postgresql.org/docs/current/libpq-ssl.html#LIBPQ-SSL-PROTECTION).
    /// Redis checks the name in every mode and needs no file.
    /// SQLite has no network, and the address of a libSQL database decides
    /// whether it uses TLS, always with the full check.
    public static func tlsRefusal(driver: DriverID, mode: TLSMode?, caCertPath: String?) -> String? {
        guard driver != .sqlite, driver != .libsql else { return nil }
        guard let mode else {
            return String(
                localized: "This version of BerryDB does not know the TLS mode this connection was saved with. Choose a TLS mode in the settings of the connection.",
                bundle: driverKitModuleBundle
            )
        }
        let hasFile = caCertPath?.isEmpty == false
        guard mode == .verifyCA, !hasFile, driver != .redis else { return nil }
        return String(
            localized: "“Verify CA” does not check the name of the server, so it needs the file of your certificate authority. Choose the file in the TLS settings of the connection, or choose “Verify certificate”, which needs none.",
            bundle: driverKitModuleBundle
        )
    }

    /// Throws `tlsRefusal`. Every driver with a network calls this before it
    /// dials, and so does what starts a client tool.
    public func checkTLSChoice() throws {
        if recognition == .new || (recognition?.known == .unchecked && !isNearServer) {
            throw DriverError.connectionFailed(ServerQuestion.notMetYet)
        }
        let mode: TLSMode? = hasUnknownTLSMode ? nil : tlsMode
        if let refusal = Self.tlsRefusal(driver: driver, mode: mode, caCertPath: caCertPath) {
            throw DriverError.connectionFailed(refusal)
        }
    }

    /// Whether `host` names this machine, which no network lies before:
    /// localhost, ::1 or an address in 127.0.0.0/8.
    public static func isThisMac(_ host: String) -> Bool {
        let host = unbracketed(host)
        if ["localhost", "::1"].contains(host.lowercased()) { return true }
        var address = in_addr()
        guard inet_pton(AF_INET, host, &address) == 1 else { return false }
        return UInt32(bigEndian: address.s_addr) >> 24 == 127
    }

    /// Whether no network lies before the server, or only one the SSH
    /// connection protects.
    public var isNearServer: Bool { throughSSHTunnel || ssh != nil || host.map(Self.isThisMac) == true }

    /// This configuration held to `server`, and to no CA file.
    public func recognised(as server: KnownServer) -> ConnectionConfig {
        var copy = self
        copy.recognition = .known(server)
        copy.caCertPath = nil
        copy.tlsMode = switch server {
        case .verified, .trusted: .verifyFull
        case .withoutTLS: .disable
        case .unchecked, .encryptedOnly: .require
        }
        return copy
    }

    /// The certificates the server may show, where any are remembered.
    public var trustedCertificates: [TrustedCertificate] { recognition?.known?.certificates ?? [] }

    /// This configuration for a client tool, which takes a file of roots, a
    /// TLS mode and the host, and nothing else. `write` puts roots into a
    /// file and returns its path.
    package func forClientTool(writing write: ([Data]) throws -> String) throws -> ConnectionConfig {
        var copy = self
        copy.recognition = nil
        guard let known = recognition?.known, known != .withoutTLS else { return copy }
        // Where no network lies before the server the tool need not check it.
        // MariaDB's client could not: it looks at no name at the end of a
        // tunnel, and has no "encrypt, whatever the certificate". It is
        // refused where the address asks for encryption.
        guard !isNearServer else {
            copy.tlsMode = asksForTLS ? .require : .prefer
            return copy
        }
        guard !trustedCertificates.isEmpty else { return copy }
        guard let check = trustedCertificates.libraryCheck, check.isForOpenSSL,
              !check.addsSystemRoots || check.name == certificateHostName
        else { throw DriverError.connectionFailed(ServerQuestion.certificateNotUsableByTool) }
        // The tool checks the name it dials and no other one. The authority
        // is the person's own.
        copy.tlsMode = check.name == certificateHostName ? .verifyFull : .verifyCA
        copy.caCertPath = check.roots.isEmpty ? nil : try write(check.roots)
        return copy
    }

    /// Whether any certificate will do.
    public var takesAnyCertificate: Bool {
        switch recognition?.known {
        case .unchecked: isNearServer
        case .encryptedOnly: true
        case .verified, .trusted, .withoutTLS, nil: false
        }
    }

    /// An IPv6 address without the brackets that keep it apart from a port.
    package static func unbracketed(_ host: String) -> String {
        host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
    }

    /// Whether `name` is an IPv4 or IPv6 address literal.
    public static func isIPAddress(_ name: String) -> Bool {
        let name = unbracketed(name)
        var ipv4 = in_addr()
        var ipv6 = in6_addr()
        return name.withCString { pointer in
            inet_pton(AF_INET, pointer, &ipv4) == 1 || inet_pton(AF_INET6, pointer, &ipv6) == 1
        }
    }

    private typealias LivePassword = OSAllocatedUnfairLock<String?>

    /// Gives this configuration and everything that was copied from it the
    /// password its account has from now on. What an open connection opens
    /// later signs in with it: another one beside it, one that cancels a
    /// statement, a client tool.
    public func changePassword(to password: String) {
        livePassword.withLock { $0 = password }
    }

    /// What the initializer does not take: the live password, whether the
    /// stored TLS mode is known, what is known of the server, whether the
    /// address asks for encryption, and the longest message.
    private func sharingState(of other: ConnectionConfig) -> ConnectionConfig {
        var copy = self
        copy.livePassword = other.livePassword
        copy.hasUnknownTLSMode = other.hasUnknownTLSMode
        copy.recognition = other.recognition
        copy.asksForTLS = other.asksForTLS
        copy.longestMessage = other.longestMessage
        return copy
    }

    /// Copy of this config whose connection the server lists under `name`.
    public func withApplicationName(_ name: String) -> ConnectionConfig {
        ConnectionConfig(
            driver: driver, name: self.name, filePath: filePath,
            host: host, port: port,
            username: username, password: password, database: database,
            tlsMode: tlsMode, caCertPath: caCertPath,
            clientCertPath: clientCertPath, clientKeyPath: clientKeyPath, ssh: ssh,
            awsAccessKeyID: awsAccessKeyID, awsSecretAccessKey: awsSecretAccessKey,
            awsSessionToken: awsSessionToken, awsRegion: awsRegion,
            additionalHosts: additionalHosts, mongoReplicaSet: mongoReplicaSet,
            mongoAuthMechanism: mongoAuthMechanism, mongoAppName: mongoAppName,
            mongoAuthDatabase: mongoAuthDatabase,
            elasticsearchAPIKey: elasticsearchAPIKey, applicationName: name,
            throughSSHTunnel: throughSSHTunnel, tlsServerName: tlsServerName,
            tunnelTargetPort: tunnelTargetPort, tunnelSocketPath: tunnelSocketPath, isReadOnly: isReadOnly
        ).sharingState(of: self)
    }

    /// Copy of this config that opens `database`, every other setting kept.
    public func withDatabase(_ database: String) -> ConnectionConfig {
        ConnectionConfig(
            driver: driver, name: name, filePath: filePath,
            host: host, port: port,
            username: username, password: password, database: database,
            tlsMode: tlsMode, caCertPath: caCertPath,
            clientCertPath: clientCertPath, clientKeyPath: clientKeyPath, ssh: ssh,
            awsAccessKeyID: awsAccessKeyID, awsSecretAccessKey: awsSecretAccessKey,
            awsSessionToken: awsSessionToken, awsRegion: awsRegion,
            additionalHosts: additionalHosts, mongoReplicaSet: mongoReplicaSet,
            mongoAuthMechanism: mongoAuthMechanism, mongoAppName: mongoAppName,
            mongoAuthDatabase: mongoAuthDatabase,
            elasticsearchAPIKey: elasticsearchAPIKey, applicationName: applicationName,
            throughSSHTunnel: throughSSHTunnel, tlsServerName: tlsServerName,
            tunnelTargetPort: tunnelTargetPort, tunnelSocketPath: tunnelSocketPath, isReadOnly: isReadOnly
        ).sharingState(of: self)
    }

    public static func sqlite(path: String, name: String? = nil) -> ConnectionConfig {
        ConnectionConfig(
            driver: .sqlite,
            name: name ?? (path as NSString).lastPathComponent,
            filePath: path
        )
    }

    public struct LibSQLEndpoint: Sendable, Equatable {
        public let baseURL: URL
        public let sanitizedHost: String
        public let authToken: String?
        public let host: String
        public let port: Int
        public let useTLS: Bool

        public init(
            baseURL: URL,
            sanitizedHost: String? = nil,
            authToken: String? = nil,
            host: String,
            port: Int,
            useTLS: Bool
        ) {
            self.baseURL = baseURL
            self.sanitizedHost = sanitizedHost ?? baseURL.absoluteString
            self.authToken = authToken
            self.host = host
            self.port = port
            self.useTLS = useTLS
        }
    }

    /// Parses a libSQL endpoint from a URL (`libsql://`, `https://`, `http://`)
    /// or bare hostname, applying `port` and `tlsMode` when not already pinned
    /// by an explicit scheme (`libsql://` and `https://` always enable TLS).
    /// Extracts any `authToken` / `auth_token` / `jwt` query parameter and strips
    /// query/fragment/userinfo from both `baseURL` and `sanitizedHost`.
    public static func parseLibSQLEndpoint(
        host rawHost: String?,
        port explicitPort: Int? = nil,
        tlsMode: TLSMode = .require
    ) -> LibSQLEndpoint? {
        let trimmed = (rawHost ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let candidate: String
        let explicitScheme: String?
        if let range = trimmed.range(of: "://") {
            let scheme = String(trimmed[..<range.lowerBound]).lowercased()
            guard scheme == "libsql" || scheme == "https" || scheme == "http" else {
                return nil
            }
            explicitScheme = scheme
            let rest = String(trimmed[range.upperBound...])
            let httpScheme = (scheme == "http") ? "http" : "https"
            candidate = "\(httpScheme)://\(rest)"
        } else {
            explicitScheme = nil
            let httpScheme = tlsMode == .disable ? "http" : "https"
            candidate = "\(httpScheme)://\(trimmed)"
        }

        guard var components = URLComponents(string: candidate),
              let parsedHost = components.host, !parsedHost.isEmpty
        else {
            return nil
        }

        let extractedAuthToken: String? = components.queryItems?
            .first { item in
                let key = item.name.lowercased()
                return (key == "authtoken" || key == "auth_token" || key == "jwt")
                    && !(item.value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            }?
            .value?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Normalize trailing slash on path while preserving any custom subpath.
        if components.path == "/" {
            components.path = ""
        } else if components.path.hasSuffix("/") {
            components.path = String(components.path.dropLast())
        }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil

        let sanitizedHost: String
        if let explicitScheme {
            var sanitizedComponents = components
            sanitizedComponents.scheme = explicitScheme
            sanitizedHost = sanitizedComponents.string ?? parsedHost
        } else if components.path.isEmpty {
            sanitizedHost = parsedHost
        } else {
            var pathOnly = parsedHost
            pathOnly += components.path
            sanitizedHost = pathOnly
        }

        let useTLS: Bool
        switch explicitScheme {
        case "http":
            useTLS = false
        case "https", "libsql":
            useTLS = true
        default:
            useTLS = tlsMode != .disable
        }

        let resolvedPort: Int
        if let urlPort = components.port {
            resolvedPort = urlPort
        } else if let explicitPort, explicitPort > 0 {
            resolvedPort = explicitPort
            let defaultPort = useTLS ? 443 : 80
            if explicitPort != defaultPort {
                components.port = explicitPort
            }
        } else {
            resolvedPort = useTLS ? 443 : 80
        }

        guard let baseURL = components.url else { return nil }
        return LibSQLEndpoint(
            baseURL: baseURL,
            sanitizedHost: sanitizedHost,
            authToken: extractedAuthToken,
            host: parsedHost,
            port: resolvedPort,
            useTLS: useTLS
        )
    }

    public static func libsql(
        host: String,
        port: Int? = nil,
        authToken: String? = nil,
        tlsMode: TLSMode = .require,
        name: String? = nil
    ) -> ConnectionConfig {
        let parsed = parseLibSQLEndpoint(host: host, port: port, tlsMode: tlsMode)
        let explicitToken = authToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedToken = (explicitToken?.isEmpty == false) ? explicitToken : parsed?.authToken
        return ConnectionConfig(
            driver: .libsql,
            name: name ?? parsed?.host ?? host,
            host: parsed?.sanitizedHost ?? host,
            port: port ?? parsed?.port ?? (tlsMode == .disable ? 80 : 443),
            password: resolvedToken,
            tlsMode: parsed.map { $0.useTLS ? (tlsMode == .disable ? .require : tlsMode) : .disable } ?? tlsMode
        )
    }

    /// Whether the driver reaches an SSH tunnel through its Unix domain socket.
    /// The others know only a host and a port, and get a port on 127.0.0.1.
    /// `RedisConnection.serverAddress(for:)` says why Redis without TLS does.
    public var dialsTunnelSocket: Bool {
        switch driver {
        case .postgres, .mysql: true
        case .redis: tlsMode != .disable
        case .sqlite, .libsql, .sqlserver, .dynamodb, .mongodb, .qdrant, .elasticsearch: false
        }
    }

    /// Whether an SSH tunnel for this connection needs a port besides its
    /// socket. In the "Automatic" setting it shows only through the open
    /// tunnel whether a Redis server has TLS, and one without is dialed at the
    /// port.
    public var needsTunnelPort: Bool { !dialsTunnelSocket || (driver == .redis && recognition != nil) }

    /// Copy of this config pointing at a different endpoint — used to swap in
    /// the local end of an SSH tunnel. Credentials travel with it, the AWS
    /// SigV4 key, token and region and the MongoDB mechanism included;
    /// `additionalHosts` and `mongoReplicaSet` do not, because the tunnel
    /// reaches exactly one host.
    /// Every caller swaps in a tunnel endpoint, so the copy is marked
    /// `throughSSHTunnel` and keeps the profile's host as `tlsServerName`
    /// and its port as `tunnelTargetPort`.
    /// `socketPath` is the tunnel's Unix domain socket, which the drivers on
    /// SwiftNIO SSL dial instead of `host`/`port`.
    public func replacingEndpoint(host: String, port: Int, socketPath: String? = nil) -> ConnectionConfig {
        ConnectionConfig(
            driver: driver, name: name, filePath: filePath,
            host: host, port: port,
            username: username, password: password, database: database,
            tlsMode: tlsMode, caCertPath: caCertPath,
            clientCertPath: clientCertPath, clientKeyPath: clientKeyPath, ssh: nil,
            awsAccessKeyID: awsAccessKeyID, awsSecretAccessKey: awsSecretAccessKey,
            awsSessionToken: awsSessionToken, awsRegion: awsRegion,
            mongoAuthMechanism: mongoAuthMechanism, mongoAppName: mongoAppName,
            mongoAuthDatabase: mongoAuthDatabase,
            elasticsearchAPIKey: elasticsearchAPIKey, applicationName: applicationName,
            throughSSHTunnel: true,
            tlsServerName: tlsServerName ?? (self.host?.isEmpty == false ? self.host : nil),
            tunnelTargetPort: throughSSHTunnel ? tunnelTargetPort : self.port,
            tunnelSocketPath: socketPath, isReadOnly: isReadOnly
        ).sharingState(of: self)
    }
}
