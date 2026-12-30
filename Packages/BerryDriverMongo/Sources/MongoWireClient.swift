import BerryDataSourceKit
import BerryDriverKit
import Foundation

/// Drives one MongoDB wire-protocol connection: handshake
/// (`MongoHandshake`), optional SCRAM auth, and command round trips over
/// OP_MSG — plus the command-builder helpers (find/aggregate/getMore/insert/update/delete/
/// listCollections) that turn driver-level requests into wire commands.
/// Everything above this (query routing, write model, introspection) talks
/// to this actor, not the transport directly — same layering as
/// `QdrantHTTPClient` sitting under `QdrantConnection`
/// just over a socket instead of REST. An actor (not a plain struct
/// like `QdrantHTTPClient`) for the counters and the transport it swaps
/// while it looks for the primary. Being an actor does not keep two
/// commands apart: a second caller enters at every `await` of the first,
/// so `runCommand` hands out turns itself (`beginRoundTrip`).
actor MongoWireClient {
    private var transport: MongoTransport
    /// Seed members to try, in order — `config.host`/`.port` first, then
 /// `config.additionalHosts` (replica-set v1).
    private let seeds: [(host: String, port: Int)]
    /// Whether the profile's mode asks for TLS at all.
    private let wantsTLS: Bool
    /// Whether the next host is dialed with TLS. Under "prefer" it is off
    /// from a server that turned out not to speak TLS until the next seed.
    private var useTLS: Bool
    /// "Prefer": a server that does not speak TLS is dialed again without
    /// it. Every other mode that asks for TLS fails there.
    private let fallsBackToPlaintext: Bool
    /// `replicaSet=<name>`, verified against each candidate's `hello`
    /// `setName` — `nil` skips the check.
    private let replicaSetName: String?
    private let throughSSHTunnel: Bool
    /// The profile, kept for the certificate check of every host dialed and
    /// for the password, which can change while the connection is open.
    private let tlsConfig: ConnectionConfig
    /// Test-only hook for connecting to a *second* host during primary
    /// discovery (e.g. "seed reports it isn't primary, reconnect to the host
    /// it names") without a real socket — mirrors the `transport:` param's
    /// existing role for the first seed. `nil` in production, where
    /// `MongoSocketTransport` is created directly.
    private let transportFactory: (@Sendable (String, Int, Bool) -> MongoTransport)?
    /// Auth source database — Mongo convention: defaults to `config.database`
    /// when given, else `"admin"` (deliberately different default from the
    /// *working* database used for find/collections, which defaults to
    /// `"test"` — see `MongoConnection.database`).
    private let authDatabase: String
    private let credentials: MongoCredentials?
    private let appName: String?
    /// Makes the client's part of the SCRAM nonce; a test passes a
    /// published conversation's.
    private let makeNonce: @Sendable () -> String
    private var requestIDCounter: Int32 = 0
    /// Whether a request is on the socket whose reply has not been read to
    /// its end, and the callers waiting for that, oldest first.
    private var roundTripInFlight = false
    private var roundTripWaiters: [CheckedContinuation<Void, Never>] = []
    private var isConnected = false
    /// What the server said of itself when the connection was made.
    private(set) var server: MongoHelloResponse?
    /// The longest reply read from the server on the socket, in bytes.
    private var longestReply = defaultLongestMessage

    /// `maxMessageSizeBytes` of every server so far
    /// (https://www.mongodb.com/docs/manual/reference/command/hello/).
    private static let defaultLongestMessage: Int64 = 48_000_000
    /// The most a server can raise it to.
    private static let mostLongestMessage: Int64 = 64 << 20

    init(
        config: ConnectionConfig, transport: MongoTransport? = nil,
        transportFactory: (@Sendable (String, Int, Bool) -> MongoTransport)? = nil,
        makeNonce: @escaping @Sendable () -> String = { SCRAM.generateNonce() }
    ) throws {
        guard let host = config.host, !host.isEmpty else {
            throw DataSourceError.connectionFailed("Missing host")
        }
        let port = config.port ?? 27017
        var seedList: [(host: String, port: Int)] = [(host, port)]
        for entry in config.additionalHosts ?? [] {
            let (extraHost, extraPort) = Self.splitHostPort(entry)
            guard !extraHost.isEmpty else { continue }
            seedList.append((extraHost, extraPort ?? 27017))
        }
        let resolvedUseTLS = config.tlsMode != .disable
        self.transport = try transport ?? Self.seedTransport(config: config, host: host, port: port, useTLS: resolvedUseTLS)
        self.seeds = seedList
        self.wantsTLS = resolvedUseTLS
        self.useTLS = resolvedUseTLS
        self.fallsBackToPlaintext = config.tlsMode == .prefer
        self.replicaSetName = config.mongoReplicaSet
        self.throughSSHTunnel = config.throughSSHTunnel
        self.tlsConfig = config
        self.transportFactory = transportFactory
        let named: [String?] = [config.mongoAuthDatabase, config.database]
        let authDatabase = named.compactMap { $0 }.first { !$0.isEmpty } ?? "admin"
        self.authDatabase = authDatabase
        self.credentials = try Self.credentials(config: config, authDatabase: authDatabase)
        self.appName = config.mongoAppName ?? config.applicationName
        self.makeNonce = makeNonce
    }

    /// Nil signs in as nobody. A mechanism the driver does not have, or one
    /// named without a user, fails here, before anything is sent.
    private static func credentials(config: ConnectionConfig, authDatabase: String) throws -> MongoCredentials? {
        let mechanism: MongoAuthMechanism?
        do {
            mechanism = try config.mongoAuthMechanism.map { try MongoAuthMechanism(named: $0) }
        } catch MongoAuthMechanism.NameError.unsupported(let name) {
            throw DataSourceError.unsupported("the authentication mechanism \(name). \(supportedMechanisms)")
        } catch {
            throw DataSourceError.unsupported("the connection names an unknown authentication mechanism. \(supportedMechanisms)")
        }
        guard let username = config.username, !username.isEmpty else {
            if let mechanism {
                throw DataSourceError.connectionFailed("\(mechanism.rawValue) needs a username")
            }
            return nil
        }
        return MongoCredentials(username: username, authDatabase: authDatabase, mechanism: mechanism)
    }

    private static let supportedMechanisms =
        "BerryDB signs in to MongoDB with \(MongoAuthMechanism.allCases.map(\.rawValue).joined(separator: " or "))."

    func connect() async throws {
        let reply = try await connectToPrimary()
        if let credentials {
            do {
                try await authenticate(credentials, mechanism: MongoHandshake.mechanism(for: credentials, reply: reply))
            } catch {
                await transport.close()
                let reason: String
                switch error {
                case DataSourceError.queryFailed(let message), DataSourceError.notAllowed(let message): reason = message
                case is CancellationError: throw DataSourceError.cancelled
                default: throw error
                }
                throw DataSourceError.connectionFailed(
                    "The server refused the sign-in with the authentication database “\(authDatabase)”, "
                        + "which has to be the one that holds the user. \(reason)"
                )
            }
        }
        server = reply
        isConnected = true
    }

    /// The first command on a socket. The reply is that of the server the
    /// socket reaches, `saslSupportedMechs` included.
    ///
    /// The size it gives is that of the messages it takes, so a smaller one
    /// than usual says nothing about its replies.
    private func handshake() async throws -> MongoHelloResponse {
        longestReply = Self.defaultLongestMessage
        let hello = MongoHelloResponse(try await runCommand(
            MongoHandshake.initialCommand(credentials: credentials, appName: appName), database: "admin"
        ))
        let stated = min(hello.maxMessageSizeBytes ?? 0, Self.mostLongestMessage)
        longestReply = max(stated, Self.defaultLongestMessage)
        return hello
    }

 // MARK: - Seeds -> primary (replica-set v1)

    /// Tries each seed in order for a TCP-reachable host, reads its handshake
    /// reply, and — if that node reports it isn't the primary — reconnects
    /// once to whatever host:port its `primary` field names. Returns the
    /// reply of the server it stays on. The handshake also
    /// confirms the server speaks OP_MSG correctly; beyond `isWritablePrimary`
    /// /`primary`/`setName` this driver still does not gate on
    /// `maxWireVersion` or any other capability field (documented scope
 /// narrowing).
    ///
    /// v1 boundary, deliberate: no background topology monitoring/heartbeats,
    /// no automatic reconnect if the primary steps down mid-session (a
    /// dropped primary hits the existing connection-lost handling, same as
    /// any other driver) — a session-level reconnect is a separate, larger
    /// feature. All reads AND writes go to whatever node this function lands
    /// on; there is no secondary read routing.
    ///
    /// Through an SSH tunnel (`throughSSHTunnel`) it never follows `primary`
    /// and fails instead; `tunnelTargetIsNotPrimary` explains why.
    private func connectToPrimary() async throws -> MongoHelloResponse {
        var lastError: Error?
        var seedsWithoutTLS = 0
        for (index, seed) in seeds.enumerated() {
            // Every host is asked for TLS first, whatever the one before it
            // answered: a replica set gets TLS member by member.
            useTLS = wantsTLS
            let candidate = index == 0 ? transport : try makeTransport(host: seed.host, port: seed.port)
            do {
                transport = try await connected(candidate, host: seed.host, port: seed.port)
            } catch {
                if error is ServerWithoutTLS { seedsWithoutTLS += 1 }
                lastError = Self.named(error, host: seed.host, port: seed.port)
                continue
            }

            let info: MongoHelloResponse
            do {
                info = try await handshake()
            } catch {
                await transport.close()
                lastError = afterFallback(error)
                continue
            }
            // A replica-set-name mismatch is a real misconfiguration (wrong
            // deployment/cluster) — surface it immediately rather than
            // quietly trying the next seed, which would just report the
            // less-useful "could not find a primary" (task scope point 6).
            try checkReplicaSetName(info, reportedBy: "\(seed.host):\(seed.port)")

            if info.isWritablePrimary != false {
                return info // primary, a standalone server, or one that didn't opine — proceed as before
            }
            if throughSSHTunnel {
                await transport.close()
                throw Self.tunnelTargetIsNotPrimary(reportedPrimary: info.primary)
            }
            guard let primaryAddress = info.primary else {
                await transport.close()
                lastError = DataSourceError.connectionFailed(
                    "\(seed.host):\(seed.port) reported it is not the primary, and named no primary to retry"
                )
                continue
            }
            await transport.close()

            let (primaryHost, primaryPort) = Self.splitHostPort(primaryAddress)
            guard !primaryHost.isEmpty else {
                lastError = DataSourceError.connectionFailed("Malformed primary address \"\(primaryAddress)\" reported by \(seed.host):\(seed.port)")
                continue
            }
            useTLS = wantsTLS
            let primaryTransport = try makeTransport(host: primaryHost, port: primaryPort ?? 27017)
            do {
                transport = try await connected(primaryTransport, host: primaryHost, port: primaryPort ?? 27017)
            } catch {
                if error is ServerWithoutTLS { seedsWithoutTLS += 1 }
                lastError = Self.named(error, host: primaryHost, port: primaryPort ?? 27017)
                continue
            }

            let primaryInfo: MongoHelloResponse
            do {
                primaryInfo = try await handshake()
            } catch {
                await transport.close()
                lastError = afterFallback(error)
                continue
            }
            try checkReplicaSetName(primaryInfo, reportedBy: primaryAddress)
            guard primaryInfo.isWritablePrimary == true else {
                await transport.close()
                lastError = DataSourceError.connectionFailed(
                    "\(primaryAddress) (reported as primary by \(seed.host):\(seed.port)) did not confirm isWritablePrimary"
                )
                continue
            }
            return primaryInfo
        }
        // The sentence advises to change the TLS mode, so it stands only
        // where nothing else failed: with one seed that failed another way,
        // or with a tunnel that may not have reached the server, the advice
        // would give up encryption for a host that is not reachable.
        if seedsWithoutTLS == seeds.count {
            if throughSSHTunnel {
                throw DataSourceError.connectionFailed(TLSMode.closedHandshakeThroughTunnelMessage)
            }
            throw DataSourceError.connectionFailed(
                fallsBackToPlaintext ? TLSMode.noSignInWithoutTLSMessage : TLSMode.serverWithoutTLSMessage
            )
        }
        let hosts = seeds.map { "\($0.host):\($0.port)" }.joined(separator: ", ")
        var message = "Could not find a primary among seed hosts (\(hosts)): " + (lastError?.localizedDescription ?? "unknown error")
        // Under "prefer" a host without TLS was reached and not signed in to.
        if seedsWithoutTLS > 0, fallsBackToPlaintext, !throughSSHTunnel {
            message += " " + TLSMode.noSignInWithoutTLSMessage
        }
        throw DataSourceError.connectionFailed(message)
    }

    /// `candidate` once it is connected. Under "prefer", a server that does
    /// not speak TLS gets a second transport without it instead. The first
    /// dial fails as soon as the server has closed the handshake, so the
    /// second follows without a wait. A certificate that is refused, a
    /// timeout and a failed login are other errors and never lead here.
    ///
    /// Anyone on the way can close the handshake, so an account is not used
    /// after that: the first command can name it, and what SCRAM sends lets a
    /// weak password be found by trying
    /// (https://www.rfc-editor.org/rfc/rfc5802#section-9). Nothing is sent
    /// then, not even that command. There is no network on the way to this Mac, and through an
    /// SSH tunnel the way to the SSH server is encrypted and its key
    /// checked, so there the sign-in goes on. It also goes on for a connection
    /// that was saved before servers were remembered and that nobody has
    /// opened since (`ServerRecognition.earlier`).
    ///
    /// A transport whose connect failed is closed here: nothing else refers
    /// to it afterwards, and an `NWConnection` that failed stays alive
    /// until it is cancelled.
    private func connected(_ candidate: MongoTransport, host: String, port: Int) async throws -> MongoTransport {
        do {
            try await candidate.connect()
            return candidate
        } catch {
            await candidate.close()
            guard error is ServerWithoutTLS, useTLS, fallsBackToPlaintext else { throw error }
            let isSavedBefore = tlsConfig.recognition == .earlier
            guard credentials == nil || throughSSHTunnel || isSavedBefore || ConnectionConfig.isThisMac(host) else { throw error }
            useTLS = false
            let plain = try makeTransport(host: host, port: port)
            do {
                try await plain.connect()
                return plain
            } catch {
                await plain.close()
                throw Self.failureWithoutTLS(error)
            }
        }
    }

    /// `error` as the message names it when another seed failed in another
    /// way: `ServerWithoutTLS` has no text of its own.
    private static func named(_ error: Error, host: String, port: Int) -> Error {
        guard error is ServerWithoutTLS else { return error }
        return DataSourceError.connectionFailed(
            "\(host):\(port) closed the TLS handshake the way a server without TLS does"
        )
    }

    /// `error`, with the fallback named when it came from a server reached
    /// without TLS under "prefer". A server that closed the TLS handshake
    /// for a reason of its own fails without TLS as well, and that failure
    /// alone would hide why TLS was given up.
    private func afterFallback(_ error: Error) -> Error {
        useTLS == wantsTLS ? error : Self.failureWithoutTLS(error)
    }

    private static func failureWithoutTLS(_ error: Error) -> DataSourceError {
        .connectionFailed(
            "The server closed the TLS handshake the way a server without TLS does, "
                + "and the connection without TLS failed too: \(error.localizedDescription)"
        )
    }

    /// Through an SSH tunnel the connection fails instead of following the
    /// `primary` the member reports: that address resolves from the bastion,
    /// so dialing it from this machine bypasses the tunnel and can reach an
    /// unrelated host of the same name. Staying on the secondary as a direct
    /// connection is not an option either: this client sends no
    /// `$readPreference`, and drivers on a single-server connection must send
    /// `primaryPreferred` precisely so a non-primary member accepts reads
    /// (https://github.com/mongodb/specifications/blob/master/source/server-selection/server-selection.md#topology-type-single).
    private static func tunnelTargetIsNotPrimary(reportedPrimary: String?) -> DataSourceError {
        let fix = "Point the SSH tunnel at the primary by setting the connection's host to the primary's address."
        guard let reportedPrimary else {
            return .connectionFailed(
                "The server behind the SSH tunnel is not the replica-set primary and reported no primary. " + fix
            )
        }
        return .connectionFailed(
            "The server behind the SSH tunnel is not the replica-set primary; it reports \(reportedPrimary) as primary. "
                + fix
        )
    }

    /// The first seed is the only address that can be the local end of an
    /// SSH tunnel, so it alone checks the certificate against the profile's
    /// host. Other seeds and a reported primary are dialed by their own
    /// names, which their certificates list. Every host is checked against
    /// the profile's CA file in the verifying modes.
    static func seedTransport(config: ConnectionConfig, host: String, port: Int, useTLS: Bool) throws -> MongoSocketTransport {
        MongoSocketTransport(
            host: host, port: port, useTLS: useTLS, serverName: config.tlsServerName,
            trust: useTLS ? try ServerTrust.custom(for: config, dialedHost: host) : nil
        )
    }

    /// A transport to another seed or a reported primary, dialed directly:
    /// through a tunnel the client never dials one.
    static func memberTransport(config: ConnectionConfig, host: String, port: Int, useTLS: Bool) throws -> MongoSocketTransport {
        MongoSocketTransport(
            host: host, port: port, useTLS: useTLS,
            trust: useTLS ? try ServerTrust.custom(for: config, dialedHost: host) : nil
        )
    }

    private func makeTransport(host: String, port: Int) throws -> MongoTransport {
        if let transportFactory { return transportFactory(host, port, useTLS) }
        return try Self.memberTransport(config: tlsConfig, host: host, port: port, useTLS: useTLS)
    }

    private func checkReplicaSetName(_ info: MongoHelloResponse, reportedBy source: String) throws {
        guard let expected = replicaSetName else { return }
        guard let actual = info.setName else {
            throw DataSourceError.connectionFailed(
                "Replica set name mismatch: expected \"\(expected)\", but \(source) is not part of any replica set"
            )
        }
        guard actual == expected else {
            throw DataSourceError.connectionFailed(
                "Replica set name mismatch: expected \"\(expected)\", but \(source) reported setName \"\(actual)\""
            )
        }
    }

    /// Same "split on the last colon when the suffix is purely numeric" rule
    /// as `MongoConnectionURI.splitHostPort`/`ConnectionSheet.splitHostPort` —
    /// duplicated rather than shared so `BerryDriverMongo` doesn't gain a
    /// dependency on `BerryUI` just for this helper.
    private static func splitHostPort(_ raw: String) -> (host: String, port: Int?) {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard let colonIndex = trimmed.lastIndex(of: ":") else { return (trimmed, nil) }
        let hostPart = String(trimmed[trimmed.startIndex..<colonIndex])
        let portPart = String(trimmed[trimmed.index(after: colonIndex)...])
        guard !hostPart.isEmpty, let port = Int(portPart) else { return (trimmed, nil) }
        return (hostPart, port)
    }

    func close() async {
        isConnected = false
        await transport.close()
    }

    /// `CommandNotFound` and `CommandNotSupported`
    /// (https://github.com/mongodb/mongo/blob/v8.0/src/mongo/base/error_codes.yml).
    private static let unknownCommandCodes: Set<Int64> = [59, 115]

    /// A server that says it has no `ping` has answered too. Azure Cosmos DB
    /// for MongoDB does not list the command among those it supports
    /// (https://learn.microsoft.com/en-us/azure/cosmos-db/mongodb/feature-support-70).
    func ping() async -> Bool {
        guard isConnected else { return false }
        guard let answer = try? await reply(to: .object([("ping", .int(1))]), database: "admin") else { return false }
        guard Self.refusal(in: answer) != nil else { return true }
        guard let code = answer["code"]?.integer else { return false }
        return Self.unknownCommandCodes.contains(code)
    }

    // MARK: - SCRAM auth

    /// Signs in with `mechanism` alone. A refusal is final: trying another
    /// mechanism after it would let a server in the middle pick the weaker.
    private func authenticate(_ credentials: MongoCredentials, mechanism: MongoAuthMechanism) async throws {
        let preparedPassword = try SCRAM.preparedPassword(
            tlsConfig.password ?? "", username: credentials.username, mechanism: mechanism
        )
        let clientFirst = SCRAM.clientFirst(username: credentials.username, nonce: makeNonce())

        let startReply = try await runCommand(.object([
            ("saslStart", .int(1)),
            ("mechanism", .string(mechanism.rawValue)),
            ("payload", .binary(Data(clientFirst.message.utf8))),
            // Ends the conversation with the server's signature. A server
            // that ignores it asks for the empty round trip below.
            ("options", .object([("skipEmptyExchange", .bool(true))])),
        ]), database: authDatabase)

        guard let conversationId = startReply["conversationId"]?.integer,
              case .binary(let payload1)? = startReply["payload"] else {
            throw DataSourceError.connectionFailed("Malformed saslStart reply")
        }
        let serverFirst = try SCRAM.parseServerFirst(String(decoding: payload1, as: UTF8.self))
        let clientFinal = try SCRAM.clientFinal(
            password: preparedPassword, clientFirst: clientFirst, serverFirst: serverFirst, mechanism: mechanism
        )

        var continueReply = try await runCommand(.object([
            ("saslContinue", .int(1)),
            ("conversationId", .int(conversationId)),
            ("payload", .binary(Data(clientFinal.message.utf8))),
        ]), database: authDatabase)

        guard case .binary(let payload2)? = continueReply["payload"] else {
            throw DataSourceError.connectionFailed("Malformed saslContinue reply")
        }
        try SCRAM.verifyServerFinal(String(decoding: payload2, as: UTF8.self), expected: clientFinal.serverSignatureExpected)

        // MongoDB's SCRAM conversation needs one more empty saslContinue to
        // reach `done: true` when the server didn't set it on the message
        // carrying `v=` — the standard SASL "client acknowledges success"
        // step. Bounded to 2 extra round trips so a server that never sets
        // `done` can't spin this forever.
        var guardCount = 0
        while case .bool(false)? = continueReply["done"], guardCount < 2 {
            continueReply = try await runCommand(.object([
                ("saslContinue", .int(1)),
                ("conversationId", .int(conversationId)),
                ("payload", .binary(Data())),
            ]), database: authDatabase)
            guardCount += 1
        }
        guard case .bool(true)? = continueReply["done"] else {
            throw DataSourceError.connectionFailed("SCRAM conversation did not reach done:true")
        }
    }

    // MARK: - Command round trip

    /// Waits until no other command is between its request and the end of
    /// its reply. The socket is one byte stream and a reply is read in two
    /// steps, the 16-byte header and then the rest, so two commands in
    /// flight take each other's bytes. Observed against MongoDB 7.0.50 with
    /// `listCollections` and `find` started together on one connection:
    /// one failed with "Malformed message length" and the other while
    /// decoding its reply's BSON. The first is what a header read returns
    /// when it gets the 16 bytes after another reply's header, which begin
    /// with that reply's flag bits, all zero.
    ///
    /// The turn passes straight to the oldest waiter, so a caller arriving
    /// in between cannot take it. A cancelled caller keeps its place and
    /// runs its command as it would without a wait, unless it asked not to:
    /// neither the send nor the reads observe cancellation.
    private func beginRoundTrip() async {
        guard roundTripInFlight else {
            roundTripInFlight = true
            return
        }
        await withCheckedContinuation { roundTripWaiters.append($0) }
    }

    private func endRoundTrip() {
        if roundTripWaiters.isEmpty {
            roundTripInFlight = false
        } else {
            roundTripWaiters.removeFirst().resume()
        }
    }

    /// - Parameter skipsWhenCancelled: whether the command is left unsent when
    ///   the caller was cancelled by its turn.
    func runCommand(_ body: BerryDocument, database: String, skipsWhenCancelled: Bool = false) async throws -> BerryDocument {
        let answer = try await reply(to: body, database: database, skipsWhenCancelled: skipsWhenCancelled)
        if let reason = Self.refusal(in: answer) {
            // Unauthorized
            // (https://www.mongodb.com/docs/manual/reference/error-codes/).
            throw answer["code"]?.integer == 13 ? DataSourceError.notAllowed(reason) : .queryFailed(reason)
        }
        return answer
    }

    /// What the server answered, be it a refusal.
    func reply(to body: BerryDocument, database: String, skipsWhenCancelled: Bool = false) async throws -> BerryDocument {
        guard case .object(let fields) = body else {
            throw DataSourceError.queryFailed("Command body must be a document")
        }
        await beginRoundTrip()
        defer { endRoundTrip() }
        if skipsWhenCancelled, Task.isCancelled { throw DataSourceError.cancelled }
        requestIDCounter += 1
        let requestID = requestIDCounter
        let requestData = MongoOpMsg.encodeRequest(requestID: requestID, body: .object(fields + [("$db", .string(database))]))

        do {
            try await transport.send(requestData)
            let headerBytes = [UInt8](try await transport.receive(exactly: 16))
            let header = try MongoOpMsg.decodeHeader(headerBytes)
            guard header.messageLength >= 16 else {
                throw DataSourceError.connectionLost("Malformed message length")
            }
            guard Int64(header.messageLength) <= longestReply else {
                // The rest of the reply is still to come, and the next one
                // would be read from the middle of it.
                await transport.close()
                throw DataSourceError.connectionLost(
                    "The server announced a reply of \(header.messageLength) bytes, more than the \(longestReply) a message can have. "
                        + "Connect again."
                )
            }
            let rest = try await transport.receive(exactly: Int(header.messageLength) - 16)
            return try MongoOpMsg.decodeReply(headerBytes + [UInt8](rest))
        } catch let error as DataSourceError {
            throw error
        } catch is CancellationError {
            throw DataSourceError.cancelled
        } catch {
            throw DataSourceError.connectionLost(error.localizedDescription)
        }
    }

    /// Why the server refused the command. Nil when it did not.
    static func refusal(in reply: BerryDocument) -> String? {
        let ok: Double?
        if case .double(let value)? = reply["ok"] {
            ok = value
        } else {
            ok = reply["ok"]?.integer.map(Double.init)
        }
        guard ok != 1.0 else { return nil }
        if case .string(let message)? = reply["errmsg"] { return message }
        return "Command failed"
    }

    // MARK: - Collections

    func listCollections(database: String) async throws -> [CollectionRef] {
        let reply = try await runCommand(.object([("listCollections", .int(1))]), database: database)
        guard case .object(let cursorFields)? = reply["cursor"],
              case .array(let batch)? = BerryDocument.object(cursorFields)["firstBatch"] else { return [] }
        return batch.compactMap { doc in
            guard case .string(let name)? = doc["name"] else { return nil }
            return CollectionRef(database: database, name: name)
        }
    }

 // MARK: - Explicit collection creation

    /// The `create` admin command — explicit collection creation, matching
    /// what a real Mongo admin UI would do rather than relying on Mongo's
    /// implicit creation-via-insert. `options` are the other fields of the
    /// command.
    func createCollection(
        database: String, collection: String, options: [(String, BerryDocument)] = []
    ) async throws {
        _ = try await runCommand(.object([("create", .string(collection))] + options), database: database)
    }

    /// The type, the options and the indexes of a collection. A view has no
    /// indexes to ask for.
    func definition(database: String, collection: String) async throws -> BerryDocument {
        let filter = BerryDocument.object([("name", .string(collection))])
        let reply = try await runCommand(.object([("listCollections", .int(1)), ("filter", filter)]), database: database)
        guard let entry = try Self.cursorPage(from: reply).documents.first else {
            throw DataSourceError.queryFailed("The collection does not exist")
        }
        let type = entry["type"] ?? .string("collection")
        var indexes: [BerryDocument] = []
        if type != .string("view") {
            var page = try await listIndexes(database: database, collection: collection, batchSize: 100)
            indexes = page.documents
            while page.cursorID != 0 {
                page = try await getMore(database: database, collection: collection, cursorID: page.cursorID, batchSize: 100)
                indexes += page.documents
            }
        }
        return .object([("type", type), ("options", entry["options"] ?? .object([])), ("indexes", .array(indexes))])
    }

    func changeCollection(database: String, collection: String, options: [(String, BerryDocument)]) async throws {
        _ = try await runCommand(.object([("collMod", .string(collection))] + options), database: database)
    }

    // MARK: - find / aggregate (cursor iteration, batched)

    struct CursorPage: Sendable {
        let documents: [BerryDocument]
        let cursorID: Int64
    }

    func find(
        database: String, collection: String, filter: BerryDocument, projection: BerryDocument?,
        sort: BerryDocument? = nil, limit: Int?, batchSize: Int
    ) async throws -> CursorPage {
        let command = Self.findCommand(
            collection: collection, filter: filter, projection: projection, sort: sort, limit: limit, batchSize: batchSize
        )
        return try Self.cursorPage(from: await runCommand(command, database: database, skipsWhenCancelled: true))
    }

    static func findCommand(
        collection: String, filter: BerryDocument, projection: BerryDocument?, sort: BerryDocument? = nil, limit: Int?, batchSize: Int? = nil
    ) -> BerryDocument {
        var fields: [(String, BerryDocument)] = [("find", .string(collection)), ("filter", filter)]
        if let batchSize { fields.append(("batchSize", .int(Int64(batchSize)))) }
        if let projection { fields.append(("projection", projection)) }
        if let sort { fields.append(("sort", sort)) }
        if let limit { fields.append(("limit", .int(Int64(limit)))) }
        return .object(fields)
    }

    /// A `$out` or `$merge` stage writes as soon as the command is sent, so one
    /// that was stopped while it waited for another command is not.
    func aggregate(database: String, collection: String, pipeline: [BerryDocument], batchSize: Int) async throws -> CursorPage {
        let command = Self.aggregateCommand(collection: collection, pipeline: pipeline, batchSize: batchSize)
        return try Self.cursorPage(from: await runCommand(command, database: database, skipsWhenCancelled: true))
    }

    static func aggregateCommand(collection: String, pipeline: [BerryDocument], batchSize: Int? = nil) -> BerryDocument {
        var cursor: [(String, BerryDocument)] = []
        if let batchSize { cursor.append(("batchSize", .int(Int64(batchSize)))) }
        return .object([("aggregate", .string(collection)), ("pipeline", .array(pipeline)), ("cursor", .object(cursor))])
    }

    func listIndexes(database: String, collection: String, batchSize: Int) async throws -> CursorPage {
        let fields: [(String, BerryDocument)] = [
            ("listIndexes", .string(collection)),
            ("cursor", .object([("batchSize", .int(Int64(batchSize)))])),
        ]
        let reply = try await runCommand(.object(fields), database: database)
        return try Self.cursorPage(from: reply)
    }

    func getMore(database: String, collection: String, cursorID: Int64, batchSize: Int) async throws -> CursorPage {
        let fields: [(String, BerryDocument)] = [
            ("getMore", .int(cursorID)),
            ("collection", .string(collection)),
            ("batchSize", .int(Int64(batchSize))),
        ]
        let reply = try await runCommand(.object(fields), database: database)
        return try Self.cursorPage(from: reply)
    }

    private static func cursorPage(from reply: BerryDocument) throws -> CursorPage {
        guard case .object(let cursorFields)? = reply["cursor"] else {
            throw DataSourceError.queryFailed("Reply had no cursor field")
        }
        let cursor = BerryDocument.object(cursorFields)
        let batchDocs: [BerryDocument]
        if case .array(let batch)? = cursor["firstBatch"] {
            batchDocs = batch
        } else if case .array(let batch)? = cursor["nextBatch"] {
            batchDocs = batch
        } else {
            batchDocs = []
        }
        return CursorPage(documents: batchDocs, cursorID: cursor["id"]?.integer ?? 0)
    }

 // MARK: - Write

    /// `document` is the Mongo document itself (unlike Qdrant's
    /// id/vector/payload wrapper — Mongo has no such split). A missing `_id`
    /// gets a client-generated ObjectId so the caller always learns the
    /// inserted id back, matching `DataSourceWriteResult.insertedID`'s
    /// contract.
    func insert(database: String, collection: String, document: BerryDocument) async throws -> (insertedCount: Int, insertedID: BerryDocument) {
        var docFields: [(String, BerryDocument)] = []
        if case .object(let f) = document { docFields = f }
        let insertedID: BerryDocument
        if let existing = document["_id"] {
            insertedID = existing
        } else {
            let generated = BerryDocument.newObjectID()
            docFields.append(("_id", generated))
            insertedID = generated
        }
        let reply = try await runCommand(.object([
            ("insert", .string(collection)),
            ("documents", .array([.object(docFields)])),
        ]), database: database)
        return (try Self.writtenCount(reply), insertedID)
    }

    /// How many documents a write command matched or wrote. The server
    /// answers `ok: 1` also when it refused a document, for instance for a
    /// duplicate `_id` or a failed validation, and says why in `writeErrors`
    /// (https://www.mongodb.com/docs/manual/reference/command/insert/#output).
    /// With a `writeConcernError` the write was applied, but a change of
    /// primary can still undo it, so it is not reported as done either.
    private static func writtenCount(_ reply: BerryDocument) throws -> Int {
        if case .array(let errors)? = reply["writeErrors"], let first = errors.first {
            guard case .string(let message)? = first["errmsg"] else {
                throw DataSourceError.queryFailed("The server refused the write")
            }
            throw DataSourceError.queryFailed(message)
        }
        if let error = reply["writeConcernError"] {
            var message = "The write was applied, but the server did not confirm that it will be kept"
            if case .string(let reason)? = error["errmsg"] { message += ": \(reason)" }
            throw DataSourceError.queryFailed(message)
        }
        return Int(reply["n"]?.integer ?? 0)
    }

    func update(
        database: String, collection: String, filter: BerryDocument, update: BerryDocument, multi: Bool,
        collation: BerryDocument? = nil
    ) async throws -> Int {
        var statement: [(String, BerryDocument)] = [("q", filter), ("u", update), ("multi", .bool(multi))]
        if let collation { statement.append(("collation", collation)) }
        let reply = try await runCommand(.object([
            ("update", .string(collection)),
            ("updates", .array([.object(statement)])),
        ]), database: database)
        return try Self.writtenCount(reply)
    }

    func delete(database: String, collection: String, filter: BerryDocument, multi: Bool) async throws -> Int {
        let reply = try await runCommand(.object([
            ("delete", .string(collection)),
            ("deletes", .array([.object([("q", filter), ("limit", .int(multi ? 0 : 1))])])),
        ]), database: database)
        return try Self.writtenCount(reply)
    }

    func drop(database: String, collection: String) async throws {
        _ = try await runCommand(.object([("drop", .string(collection))]), database: database)
    }

    /// MongoDB's wire protocol requires each index spec to carry an explicit
    /// `name` — real drivers derive one from the keys when the caller
    /// doesn't supply one (e.g. `{email: 1, age: -1}` → `"email_1_age_-1"`);
    /// `options` may override it with its own `"name"` field.
    func createIndex(database: String, collection: String, keys: BerryDocument, options: BerryDocument?) async throws {
        var indexSpec: [(String, BerryDocument)] = [("key", keys)]
        var explicitName: String?
        if case .object(let optFields)? = options, case .string(let n)? = BerryDocument.object(optFields)["name"] {
            explicitName = n
        }
        indexSpec.append(("name", .string(explicitName ?? Self.defaultIndexName(for: keys))))
        if case .object(let optFields)? = options {
            indexSpec.append(contentsOf: optFields.filter { $0.0 != "name" })
        }
        _ = try await runCommand(.object([
            ("createIndexes", .string(collection)),
            ("indexes", .array([.object(indexSpec)])),
        ]), database: database)
    }

    func dropIndex(database: String, collection: String, indexName: String) async throws {
        _ = try await runCommand(.object([
            ("dropIndexes", .string(collection)),
            ("index", .string(indexName)),
        ]), database: database)
    }

    /// `renameCollection` is an admin-level command — it must run against
    /// the `admin` database (not `database`) using fully-qualified names,
    /// per MongoDB's wire protocol, regardless of which database the
    /// collection actually lives in. Without `dropsTarget` a name collision
    /// fails loudly instead of silently destroying a pre-existing target
    /// (this is what keeps a rename classifiable as `.safe` at the
    /// danger-guard layer).
    func renameCollection(database: String, collection: String, newName: String, dropsTarget: Bool = false) async throws {
        _ = try await runCommand(.object([
            ("renameCollection", .string("\(database).\(collection)")),
            ("to", .string("\(database).\(newName)")),
            ("dropTarget", .bool(dropsTarget)),
        ]), database: "admin")
    }

    // MARK: - User management

    /// `usersInfo: 1` lists every user scoped to `database` — real MongoDB
    /// admin command, roles come back as `{role, db}` pairs; role names only
    /// are kept (v1: every role is scoped to the connection's own working
 /// database).
    /// With `roleDatabase`, a role of any other database is listed as
    /// `role@database`.
    func usersInfo(database: String, roleDatabase: String? = nil) async throws -> [DataSourceUserInfo] {
        let reply = try await runCommand(.object([("usersInfo", .int(1))]), database: database)
        guard case .array(let users)? = reply["users"] else { return [] }
        return users.compactMap { doc -> DataSourceUserInfo? in
            guard case .string(let username)? = doc["user"] else { return nil }
            var roles: [String] = []
            if case .array(let roleDocs)? = doc["roles"] {
                roles = roleDocs.compactMap { roleDoc -> String? in
                    guard case .string(let role)? = roleDoc["role"] else { return nil }
                    guard let roleDatabase, case .string(let owner)? = roleDoc["db"], owner != roleDatabase else { return role }
                    return "\(role)@\(owner)"
                }
            }
            return DataSourceUserInfo(username: username, roles: roles)
        }
    }

    /// A role given as a plain name belongs to the database the command runs
    /// in (https://www.mongodb.com/docs/manual/reference/command/createUser/#roles),
    /// so an account kept elsewhere than its roles names `roleDatabase`.
    func createUser(
        database: String, username: String, password: String, roles: [String], roleDatabase: String? = nil
    ) async throws {
        let roleDocuments = roles.map { role -> BerryDocument in
            guard let roleDatabase else { return .string(role) }
            return .object([("role", .string(role)), ("db", .string(roleDatabase))])
        }
        _ = try await runCommand(.object([
            ("createUser", .string(username)),
            ("pwd", .string(password)),
            ("roles", .array(roleDocuments)),
        ]), database: database)
    }

    func dropUser(database: String, username: String) async throws {
        _ = try await runCommand(.object([("dropUser", .string(username))]), database: database)
    }

    /// `updateUser` leaves what it is not given, the roles among it, as it
    /// is (https://www.mongodb.com/docs/manual/reference/command/updateUser/).
    /// The server calculates what it stores from the password itself, for
    /// each SCRAM mechanism it is told. The user's own are named, so that one
    /// who was limited to SCRAM-SHA-256 stays so. A server before version 4.0
    /// lists none and has only one.
    func changePassword(database: String, username: String, password: String) async throws {
        let asked = BerryDocument.object([("user", .string(username)), ("db", .string(database))])
        let reply = try await runCommand(.object([("usersInfo", asked)]), database: database)
        var command: [(String, BerryDocument)] = [("updateUser", .string(username)), ("pwd", .string(password))]
        if case .array(let users)? = reply["users"], let mechanisms = users.first?["mechanisms"] {
            command.append(("mechanisms", mechanisms))
        }
        _ = try await runCommand(.object(command), database: database)
    }

    nonisolated func signsIn(as username: String, database: String) -> Bool {
        credentials?.username == username && authDatabase == database
    }

    nonisolated func useFromNowOn(password: String) { tlsConfig.changePassword(to: password) }

    private static func defaultIndexName(for keys: BerryDocument) -> String {
        guard case .object(let fields) = keys else { return "index" }
        return fields.map { key, value in
            let direction: String
            switch value {
            case .int(let n): direction = String(n)
            case .double(let d): direction = String(d)
            case .string(let s): direction = s
            default: direction = "1"
            }
            return "\(key)_\(direction)"
        }.joined(separator: "_")
    }
}
