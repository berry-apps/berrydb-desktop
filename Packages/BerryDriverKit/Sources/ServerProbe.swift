import Foundation
import Network
import os
import Security

/// What a server shows to somebody who has not said who they are.
public enum ServerOffer: Hashable, Sendable {
    /// The certificates as the server sent them, its own first, in DER.
    case certificate([Data])
    case withoutTLS
}

/// Asks a server for its certificate and hangs up. No user name, password or
/// database name is sent: the TLS handshake ends as soon as the certificate
/// is here, before the client's part of it is complete.
///
/// PostgreSQL, MySQL and SQL Server agree on TLS in their own protocol first,
/// which `TLSPrelude` speaks below the TLS layer of Network.framework
/// (https://developer.apple.com/documentation/network/nwprotocolframer/instance/prependapplicationprotocol(options:)).
package struct ServerProbe: Sendable {
    enum Engine: Hashable, Sendable {
        case postgres, mysql, sqlserver, redis, mongodb, http
    }

    let engine: Engine
    let host: String
    let port: Int
    /// The name sent as SNI, nil for none.
    let serverName: String?
    /// The name or address the person knows the server by.
    package let checkedName: String
    let shownPort: Int
    /// The socket of an SSH tunnel, dialed in place of `host` and `port`
    /// where the driver does so: such a tunnel has no port.
    private var socketPath: String?
    private var limit: Duration

    /// The checks for the servers `config` may dial, in order: more than one
    /// for the members of a MongoDB replica set. None for a driver that takes
    /// no part in recognising servers or a configuration without an address.
    package static func all(for config: ConnectionConfig) -> [ServerProbe] {
        guard let first = ServerProbe(config) else { return [] }
        guard config.driver == .mongodb, !config.throughSSHTunnel else { return [first] }
        let members: [ServerProbe] = (config.additionalHosts ?? []).compactMap { entry in
            let address = URLComponents(string: "mongodb://" + entry.trimmingCharacters(in: .whitespaces))
            guard let host = address?.host, !host.isEmpty else { return nil }
            return ServerProbe(engine: .mongodb, host: host, port: address?.port ?? config.driver.defaultPort, name: host)
        }
        return [first] + members
    }

    /// What the first server that answers offers, and which one it was.
    package static func firstOffer(_ probes: [ServerProbe]) async throws -> (ServerOffer, ServerProbe) {
        var failure: (any Error)?
        for probe in probes {
            do {
                return (try await probe.offer(), probe)
            } catch {
                try Task.checkCancellation()
                failure = failure ?? error
            }
        }
        throw failure ?? DriverError.connectionFailed("Missing host")
    }

    /// This check with less time for an answer.
    package func within(_ limit: Duration) -> ServerProbe {
        var probe = self
        probe.limit = limit
        return probe
    }

    package init?(_ config: ConnectionConfig) {
        switch config.driver {
        case .postgres: self.init(engine: .postgres, config)
        case .mysql: self.init(engine: .mysql, config)
        case .sqlserver: self.init(engine: .sqlserver, config)
        case .redis: self.init(engine: .redis, config)
        case .mongodb: self.init(engine: .mongodb, config)
        case .qdrant, .elasticsearch, .dynamodb: self.init(engine: .http, config)
        case .sqlite, .libsql: return nil
        }
    }

    private init?(engine: Engine, _ config: ConnectionConfig) {
        guard let host = config.host, !host.isEmpty else { return nil }
        let name = config.certificateHostName ?? host
        // Without a port the DynamoDB client dials the one of a local server.
        let usualPort = config.driver == .dynamodb ? 8000 : config.driver.defaultPort
        self.init(engine: engine, host: host, port: config.port ?? usualPort, name: name, shownPort: config.tunnelTargetPort)
        socketPath = config.dialsTunnelSocket ? config.tunnelSocketPath : nil
    }

    init(engine: Engine, host: String, port: Int, name: String, shownPort: Int? = nil, limit: Duration = .seconds(10)) {
        (self.engine, self.port, self.limit) = (engine, port, limit)
        self.host = ConnectionConfig.unbracketed(host)
        checkedName = ConnectionConfig.unbracketed(name)
        self.shownPort = shownPort ?? port
        serverName = ConnectionConfig.isIPAddress(name) ? nil : name
    }

    package func offer() async throws -> ServerOffer {
        // Redis waits for the end of a line, which a TLS hello may not
        // contain, so a server without TLS might never answer one.
        if engine == .redis, await isWithoutTLS() { return .withoutTLS }
        do {
            return try await handshake()
        } catch {
            if engine == .http || engine == .mongodb, await isWithoutTLS() { return .withoutTLS }
            throw error
        }
    }

    // MARK: - TLS

    private func handshake() async throws -> ServerOffer {
        let found = Found()
        let tls = NWProtocolTLS.Options()
        let security = tls.securityProtocolOptions
        if let serverName { sec_protocol_options_set_tls_server_name(security, serverName) }
        // TLS 1.0, as old as the drivers accept, so that this check refuses
        // no server they can sign in to.
        if let oldest = tls_protocol_version_t(rawValue: 0x0301) {
            sec_protocol_options_set_min_tls_protocol_version(security, oldest)
        }
        // For the same reason with old ciphers, such as those with an RSA key
        // exchange. Nothing is sent under them.
        sec_protocol_options_append_tls_ciphersuite_group(security, .compatibility)
        sec_protocol_options_append_tls_ciphersuite_group(security, .legacy)
        let queue = DispatchQueue(label: "berrydb.server.probe")
        sec_protocol_options_set_verify_block(security, { metadata, _, complete in
            var chain: [Data] = []
            sec_protocol_metadata_access_peer_certificate_chain(metadata) { certificate in
                let reference = sec_certificate_copy_ref(certificate).takeRetainedValue()
                chain.append(SecCertificateCopyData(reference) as Data)
            }
            if !chain.isEmpty { found.set(.certificate(chain)) }
            complete(false)
        }, queue)

        let parameters: NWParameters
        if let prelude = TLSPrelude.Kind(engine) {
            parameters = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
            let options = NWProtocolFramer.Options(definition: TLSPrelude.definition)
            options[TLSPrelude.setupKey] = TLSPrelude.Setup(kind: prelude, tls: tls, found: found)
            parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        } else {
            parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        }
        let error = await Self.end(of: connection(parameters), on: queue, within: limit, found: found)
        if let offer = found.offer { return offer }
        if let failure = found.failure { throw failure }
        switch error as? NWError {
        case .posix(let code)?: throw DriverError.connectionFailed(String(cString: strerror(code.rawValue)))
        case .dns?: throw DriverError.connectionFailed("The host \(checkedName) was not found.")
        case .tls(let status)?: throw DriverError.connectionFailed("The TLS handshake failed (\(status)).")
        default: throw error
        }
    }

    private func connection(_ parameters: NWParameters) -> NWConnection {
        // The drivers on SwiftNIO and FreeTDS dial past the proxies of the
        // system, and the check has to reach the server that they do.
        parameters.preferNoProxies = engine != .mongodb && engine != .http
        if let socketPath { return NWConnection(to: .unix(path: socketPath), using: parameters) }
        return NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: UInt16(clamping: port)) ?? 0, using: parameters)
    }

    private static func end(
        of connection: NWConnection, on queue: DispatchQueue, within limit: Duration, found: Found
    ) async -> any Error {
        defer { found.forgetAction() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let once = OSAllocatedUnfairLock<CheckedContinuation<any Error, Never>?>(initialState: continuation)
                let finish: @Sendable (any Error) -> Void = { error in
                    let waiting = once.withLock { waiting in
                        defer { waiting = nil }
                        return waiting
                    }
                    waiting?.resume(returning: error)
                    if waiting != nil { connection.cancel() }
                }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .failed(let error), .waiting(let error): finish(error)
                    case .cancelled: finish(CancellationError())
                    default: break
                    }
                }
                found.whenSet { finish(CancellationError()) }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + limit.inSeconds) { finish(DriverError.connectionFailed(
                        "No answer from the server within \(limit): the connection or TLS handshake timed out")) }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    // MARK: - Without TLS

    /// Whether the server talks to clients without TLS and does not speak
    /// TLS. That it closes a TLS handshake proves nothing: the end of an SSH
    /// tunnel and a load balancer do so as well when they reach no server.
    private func isWithoutTLS() async -> Bool {
        let plain = await answer(to: plainRequest, ofAtLeast: engine == .mongodb ? 16 : 5)
        guard let plain, isAnswer(plain) else { return false }
        // Some servers take both on one port.
        let toHello = await answer(to: Self.clientHello, ofAtLeast: 5) ?? Data()
        // An alert or a handshake message
        // (https://www.rfc-editor.org/rfc/rfc8446#section-5.1).
        if toHello.first == 0x15 || toHello.first == 0x16 { return false }
        // A web server also says this on its port for TLS to a request that
        // is not encrypted.
        let isRefused = engine == .http && String(decoding: plain, as: UTF8.self).split(separator: " ").dropFirst().first == "400"
        return !isRefused || isAnswer(toHello)
    }

    /// A harmless request that is not encrypted.
    private var plainRequest: Data {
        switch engine {
        case .redis: Data("PING\r\n".utf8)
        case .mongodb: Self.mongoHello
        default: Data("HEAD / HTTP/1.1\r\nHost: \(host)\r\nConnection: close\r\n\r\n".utf8)
        }
    }

    private func isAnswer(_ data: Data) -> Bool {
        switch engine {
        case .redis: data.first == UInt8(ascii: "+") || data.first == UInt8(ascii: "-")
        // An OP_MSG that answers request 1.
        case .mongodb: data.count >= 16 && data.dropFirst(8).prefix(8).elementsEqual([1, 0, 0, 0, 0xDD, 7, 0, 0])
        default: data.starts(with: Data("HTTP/".utf8))
        }
    }

    /// What the server says to `request` without TLS: empty when it closes
    /// the connection, nil when it cannot be reached or stays silent. `length`
    /// is no more than its shortest answer has, or that one is missed: a TLS
    /// alert has 7 bytes.
    private func answer(to request: Data, ofAtLeast length: Int) async -> Data? {
        let plain = connection(NWParameters(tls: nil, tcp: NWProtocolTCP.Options()))
        let queue = DispatchQueue(label: "berrydb.server.probe.plain")
        let found = Found()
        let answer = OSAllocatedUnfairLock<Data?>(initialState: nil)
        plain.send(content: request, completion: .idempotent)
        plain.receive(minimumIncompleteLength: length, maximumLength: 512) { data, _, _, _ in
            guard found.offer == nil else { return }
            answer.withLock { $0 = data ?? Data() }
            found.set(.withoutTLS)
        }
        _ = await Self.end(of: plain, on: queue, within: min(limit, .seconds(5)), found: found)
        return answer.withLock { $0 }
    }

    /// `{hello: 1, $db: "admin"}` as OP_MSG with the number 1
    /// (https://www.mongodb.com/docs/manual/reference/mongodb-wire-protocol/#op_msg).
    static let mongoHello: Data = {
        var fields: [UInt8] = [0x10]
        fields += Array("hello\0".utf8)
        fields += [1, 0, 0, 0, 0x02]
        fields += Array("$db\0".utf8)
        fields += [6, 0, 0, 0]
        fields += Array("admin\0\0".utf8)
        let length = UInt8(fields.count + 4)
        var message: [UInt8] = [length + 21, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0xDD, 7, 0, 0]
        message += [0, 0, 0, 0, 0, length, 0, 0, 0]
        message += fields
        return Data(message)
    }()

    /// The start of a TLS 1.2 handshake
    /// (https://www.rfc-editor.org/rfc/rfc5246#section-7.4.1.2), which a
    /// server with TLS answers with a message of its own or an alert. It is
    /// filled up (https://www.rfc-editor.org/rfc/rfc7685) so that the low byte
    /// of its length is the end of a line: a Redis server without TLS answers
    /// a line at once and waits for one otherwise.
    static let clientHello: Data = {
        let suites: [UInt8] = [
            0xC0, 0x2B, 0xC0, 0x2F, 0xC0, 0x2C, 0xC0, 0x30, 0xC0, 0x13, 0xC0, 0x14, 0x00, 0x9C, 0x00, 0x2F, 0x00, 0x35,
        ]
        let extensions: [UInt8] = [
            0, 10, 0, 6, 0, 4, 0, 0x1D, 0, 0x17, // the curves X25519 and P-256
            0, 11, 0, 2, 1, 0, // points as they are
            0, 13, 0, 10, 0, 8, 4, 3, 8, 4, 4, 1, 2, 1, // signatures
        ]
        let length = 262
        var hello: [UInt8] = [3, 3]
        for _ in 0..<32 { hello.append(UInt8.random(in: 0...255)) }
        hello += [0, 0, UInt8(suites.count)]
        hello += suites
        hello += [1, 0]
        let rest = length - hello.count - 2
        hello += [0, UInt8(rest)]
        hello += extensions
        let filling = rest - extensions.count - 4
        hello += [0, 21, 0, UInt8(filling)]
        hello += [UInt8](repeating: 0, count: filling)
        return Data([0x16, 3, 1, 1, 0x0A, 1, 0, 1, 6] + hello)
    }()

    /// The first thing found out, from whichever queue it comes.
    final class Found: Sendable {
        private struct State {
            var offer: ServerOffer?
            var failure: DriverError?
            var whenSet: (@Sendable () -> Void)?
        }
        private let state = OSAllocatedUnfairLock(initialState: State())

        var offer: ServerOffer? { state.withLock { $0.offer } }
        var failure: DriverError? { state.withLock { $0.failure } }

        func set(_ offer: ServerOffer) {
            let action = state.withLock { state in
                if state.offer == nil { state.offer = offer }
                defer { state.whenSet = nil }
                return state.whenSet
            }
            action?()
        }

        /// The action holds the connection, whose options hold this.
        func forgetAction() { state.withLock { $0.whenSet = nil } }

        func fail(_ message: String) {
            state.withLock { $0.failure = $0.failure ?? .connectionFailed(message) }
        }

        func whenSet(_ action: @escaping @Sendable () -> Void) {
            let isSet = state.withLock { state in
                if state.offer == nil { state.whenSet = action }
                return state.offer != nil
            }
            if isSet { action() }
        }
    }
}

extension Duration {
    var inSeconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

/// The part of a database protocol that comes before TLS.
final class TLSPrelude: NWProtocolFramerImplementation {
    enum Kind: Sendable {
        case postgres, mysql, sqlserver

        init?(_ engine: ServerProbe.Engine) {
            switch engine {
            case .postgres: self = .postgres
            case .mysql: self = .mysql
            case .sqlserver: self = .sqlserver
            case .redis, .mongodb, .http: return nil
            }
        }
    }

    struct Setup {
        let kind: Kind
        let tls: NWProtocolTLS.Options
        let found: ServerProbe.Found
    }

    static let label = "BerryDB TLS prelude"
    static let definition = NWProtocolFramer.Definition(implementation: TLSPrelude.self)
    static let setupKey = "setup"
    private static let otherProtocol = "The server at this address did not answer as this kind of database does. Check the host and the port."

    private let setup: Setup?
    private var isReady = false
    /// The bytes left of the TDS packet that is being read.
    private var left = 0

    init(framer: NWProtocolFramer.Instance) {
        setup = framer.options[Self.setupKey] as? Setup
    }

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        switch setup?.kind {
        case .postgres:
            // SSLRequest: https://www.postgresql.org/docs/current/protocol-message-formats.html
            framer.writeOutput(data: Data([0, 0, 0, 8, 0x04, 0xD2, 0x16, 0x2F]))
        case .sqlserver:
            framer.writeOutput(data: Self.tdsPacket(Self.preLogin))
        case .mysql, nil:
            break
        }
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        guard !isReady else {
            if setup?.kind == .sqlserver { return unwrap(framer) }
            return 0
        }
        switch setup?.kind {
        case .postgres: return readPostgres(framer)
        case .mysql: return readMySQL(framer)
        case .sqlserver: return readPreLogin(framer)
        case nil: return 0
        }
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        // Only SQL Server's TLS runs through here, each piece in a packet.
        var rest = messageLength
        while rest > 0 {
            let length = min(rest, 4088)
            framer.writeOutput(data: Self.tdsHeader(length: length))
            do { try framer.writeOutputNoCopy(length: length) } catch { return }
            rest -= length
        }
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}

    private func startTLS(_ framer: NWProtocolFramer.Instance, passesThrough: Bool = true) {
        guard let setup else { return }
        isReady = true
        do {
            try framer.prependApplicationProtocol(options: setup.tls)
        } catch {
            setup.found.fail("\(error)")
            framer.markFailed(error: nil)
            return
        }
        if passesThrough {
            framer.passThroughInput()
            framer.passThroughOutput()
        }
        framer.markReady()
    }

    private func end(_ framer: NWProtocolFramer.Instance, withoutTLS: Bool, _ message: String = "") {
        isReady = true
        if withoutTLS { setup?.found.set(.withoutTLS) } else { setup?.found.fail(message) }
        framer.markFailed(error: nil)
    }

    /// The next `length` bytes, nil until they are here.
    private func bytes(_ length: Int, _ framer: NWProtocolFramer.Instance, takes: Bool = true) -> [UInt8]? {
        var read: [UInt8]?
        _ = framer.parseInput(minimumIncompleteLength: length, maximumLength: length) { buffer, _ in
            guard let buffer, buffer.count >= length else { return 0 }
            read = Array(buffer.prefix(length))
            return takes ? length : 0
        }
        return read
    }

    private func readPostgres(_ framer: NWProtocolFramer.Instance) -> Int {
        guard let answer = bytes(1, framer)?.first else { return 1 }
        switch answer {
        case UInt8(ascii: "S"): startTLS(framer)
        case UInt8(ascii: "N"): end(framer, withoutTLS: true)
        default: end(framer, withoutTLS: false, Self.otherProtocol)
        }
        return 0
    }

    /// The greeting and the answer that asks for TLS
    /// (https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_connection_phase_packets_protocol_handshake_v10.html).
    private func readMySQL(_ framer: NWProtocolFramer.Instance) -> Int {
        guard let header = bytes(4, framer, takes: false) else { return 4 }
        let length = Int(header[0]) | Int(header[1]) << 8 | Int(header[2]) << 16
        guard (1...4096).contains(length) else {
            end(framer, withoutTLS: false, Self.otherProtocol)
            return 0
        }
        guard let packet = bytes(4 + length, framer) else { return 4 + length }
        let body = packet.dropFirst(4)
        // An error packet: the server does not take this client.
        if body.first == 0xFF {
            end(framer, withoutTLS: false, String(decoding: body.dropFirst(3), as: UTF8.self))
            return 0
        }
        // The version ends with a zero; 8 bytes of salt, a filler and the
        // number of the connection come before the abilities of the server.
        guard body.first == 10, let zero = body.dropFirst().firstIndex(of: 0), packet.count > zero + 15 else {
            end(framer, withoutTLS: false, Self.otherProtocol)
            return 0
        }
        let offersTLS = packet[zero + 15] & 0x08 != 0
        guard offersTLS else {
            end(framer, withoutTLS: true)
            return 0
        }
        // CLIENT_PROTOCOL_41, CLIENT_SSL, CLIENT_SECURE_CONNECTION, CLIENT_PLUGIN_AUTH.
        let request: [UInt8] = [32, 0, 0, header[3] &+ 1, 0x00, 0x8A, 0x08, 0x00, 0, 0, 0, 1, 45] + [UInt8](repeating: 0, count: 23)
        framer.writeOutput(data: Data(request))
        startTLS(framer)
        return 0
    }

    // MARK: TDS

    /// PRELOGIN with a version and "encryption is on"
    /// (https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tds/60f56408-0188-4cd5-8b90-25c6f2423868).
    private static let preLogin: [UInt8] = [
        0x00, 0, 11, 0, 6, // VERSION at 11
        0x01, 0, 17, 0, 1, // ENCRYPTION at 17
        0xFF,
        0, 0, 0, 0, 0, 0,
        0x01,
    ]

    private static func tdsHeader(length: Int) -> Data {
        let total = length + 8
        return Data([0x12, 0x01, UInt8(total >> 8), UInt8(total & 0xFF), 0, 0, 0, 0])
    }

    private static func tdsPacket(_ body: [UInt8]) -> Data { tdsHeader(length: body.count) + Data(body) }

    private func readPreLogin(_ framer: NWProtocolFramer.Instance) -> Int {
        guard let header = bytes(8, framer, takes: false) else { return 8 }
        let length = Int(header[2]) << 8 | Int(header[3])
        guard header[0] == 0x04, length > 8 else {
            end(framer, withoutTLS: false, Self.otherProtocol)
            return 0
        }
        guard let packet = bytes(length, framer) else { return length }
        let body = Array(packet.dropFirst(8))
        var position = 0
        while position + 4 < body.count, body[position] != 0xFF {
            let offset = Int(body[position + 1]) << 8 | Int(body[position + 2])
            if body[position] == 0x01, offset < body.count {
                switch body[offset] {
                case 0x02: end(framer, withoutTLS: true) // ENCRYPT_NOT_SUP
                case 0x00: // ENCRYPT_OFF: the login alone would be encrypted.
                    let message = DriverError.sqlServerEncryptionFailure(mode: .require, certificateName: nil)
                    end(framer, withoutTLS: false, message)
                default: startTLS(framer, passesThrough: false)
                }
                return 0
            }
            position += 5
        }
        end(framer, withoutTLS: false, Self.otherProtocol)
        return 0
    }

    /// Takes the TLS bytes out of the packets they come in.
    private func unwrap(_ framer: NWProtocolFramer.Instance) -> Int {
        while true {
            if left == 0 {
                guard let header = bytes(8, framer) else { return 8 }
                left = max(0, (Int(header[2]) << 8 | Int(header[3])) - 8)
                continue
            }
            var taken = 0
            _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: left) { buffer, _ in
                taken = min(left, buffer?.count ?? 0)
                return 0
            }
            guard taken > 0 else { return 1 }
            let message = NWProtocolFramer.Message(instance: framer)
            guard framer.deliverInputNoCopy(length: taken, message: message, isComplete: false) else { return 0 }
            left -= taken
        }
    }
}
