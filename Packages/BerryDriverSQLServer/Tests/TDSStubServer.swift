import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import Darwin
import Foundation

/// A SQL Server as far as a login and statements without a result go, for the
/// ways a connection can end. It speaks TDS 7.3, encrypted as `Encryption` says
/// (https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tds/),
/// and answers every batch with success, except for the ones that contain a
/// word of `Order`.
final class TDSStubServer: @unchecked Sendable {
    enum Login {
        case accepted
        /// Error 18456, then the end of the connection, as for a password
        /// that is wrong.
        case refused
        /// The connection ends before the server has answered anything.
        case dropped
        /// No answer at all.
        case silent
        /// Accepted, with the request to sign in at 127.0.0.1 and this port
        /// instead.
        case sentOn(port: Int)
    }

    /// What the server says about encryption, and does.
    enum Encryption {
        case none
        /// As SQL Server with a certificate: the client chooses between the
        /// whole session and the login alone.
        case offered(certPath: String, keyPath: String)
        /// The login alone, whatever the client asks for.
        case loginOnly(certPath: String, keyPath: String)
        /// The whole session. A client without encryption is hung up on.
        case forced(certPath: String, keyPath: String)
        /// None, and a client that asks for the whole session gets no answer
        /// but the end of the connection.
        case closedWhenAsked
    }

    /// How a login reached the server.
    enum Arrival: Equatable {
        case plain
        /// Encrypted, and the rest of the session is not.
        case loginEncrypted
        case encrypted
    }

    /// What a statement makes the stub do.
    enum Order: String, CaseIterable {
        /// Error 208, and the connection goes on.
        case fail = "berry_fail"
        /// Ends the connection instead of answering.
        case close = "berry_close"
        case reset = "berry_reset"
        /// A message of severity 5, then the end.
        case noticeThenClose = "berry_notice_close"
        /// An error of severity 21, then the end, with the answer unfinished.
        case errorThenClose = "berry_error_close"
        /// The same error, the end of the answer, and then that of the
        /// connection, which the client has not seen yet when it has read the
        /// answer. SQL Server 2022 and 2025 end a running statement this way
        /// after a KILL.
        case kill = "berry_kill"
        /// One row of a result, then as `kill`.
        case rowThenKill = "berry_row_kill"
        /// Error 208 for the first statement of a batch, then as `kill`.
        case failThenKill = "berry_batch_kill"
        /// One row of a result, then the end.
        case rowThenClose = "berry_row_close"
        /// One row of a result, then error 2020, and the connection goes on,
        /// as for the references of a module with a name that is not found.
        case rowThenError = "berry_row_error"
        /// Success, then the end while the client is idle.
        case answerThenClose = "berry_idle_close"
    }

    /// What a script answers to a batch. The connection goes on.
    enum Reply {
        case rows([[BerryValue]])
        /// Error 1222, as after a wait for a lock.
        case lockTimeout
        /// Error 208.
        case failure
    }

    static let missingObject = "Invalid object name 'nowhere'."
    static let unresolved = "The dependencies reported for entity \"dbo.secret\" might not include references to all columns."
    static let lockedOut = "Lock request time out period exceeded."
    static let refusal = "Login failed for user 'sa'."
    static let notice = "A notice of the server."
    static let killed = "Cannot continue the execution because the session is in the kill state."

    let port: Int
    private let listener: Int32
    private let login: Login
    private let answersSessionShort: Bool
    private let script: (@Sendable (String) -> Reply?)?
    private let lock = NSLock()
    private var isStopped = false
    private var connected = 0
    private let encryption: Encryption
    private var arrived: [Arrival] = []
    private var named: [String?] = []

    /// `answersSessionShort` gives the question for the session's number one
    /// column in place of two. `script` gets the text of each batch, and nil
    /// leaves the answer to `Order`.
    init(
        login: Login = .accepted, encryption: Encryption = .none, answersSessionShort: Bool = false,
        script: (@Sendable (String) -> Reply?)? = nil
    ) throws {
        self.script = script
        self.login = login
        self.encryption = encryption
        self.answersSessionShort = answersSessionShort
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isListening = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && listen(descriptor, 8) == 0
                    && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard descriptor >= 0, isListening else {
            let code = errno
            if descriptor >= 0 { Darwin.close(descriptor) }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        listener = descriptor
        port = Int(UInt16(bigEndian: address.sin_port))
        Thread.detachNewThread { [self] in acceptConnections() }
    }

    func stop() { lock.withLock { isStopped = true } }

    /// A connection of the driver, for a server without encryption.
    func connect() async throws -> SQLServerConnection {
        try await SQLServerConnection(config: ConnectionConfig(
            driver: .sqlserver, name: "stub", host: "127.0.0.1", port: port, username: "sa", password: "not-a-password", tlsMode: .disable
        ))
    }

    /// How often a client connected, with or without a login.
    var connections: Int { lock.withLock { connected } }

    /// Every login the server was sent, in order.
    var arrivals: [Arrival] { lock.withLock { arrived } }

    /// The server each of them named, nil where it cannot be read.
    var serverNames: [String?] { lock.withLock { named } }

    private func acceptConnections() {
        while !lock.withLock({ isStopped }) {
            var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&waiting, 1, 50) > 0 else { continue }
            let client = accept(listener, nil, nil)
            guard client >= 0 else { continue }
            lock.withLock { connected += 1 }
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            Thread.detachNewThread { [self] in
                let connection = Client(client)
                serve(connection)
                connection.close()
            }
        }
        Darwin.close(listener)
    }

    // MARK: - One connection

    private func serve(_ client: Client) {
        switch login {
        case .dropped:
            return
        case .silent:
            while readMessage(client) != nil {}
            return
        case .accepted, .refused, .sentOn:
            break
        }
        guard let hello = readMessage(client) else { return }
        // PRELOGIN: the version, and the encryption.
        let asked = Self.askedEncryption(hello)
        if case .closedWhenAsked = encryption, asked == Self.on { return }
        let answer = Self.encryptionFlag(encryption, asked: asked)
        send(client, [0, 0, 11, 0, 6, 1, 0, 17, 0, 1, 0xFF, 16, 0, 0x10, 0, 0, 0, answer.flag])
        guard !answer.hangsUp else { return }
        if answer.flag != Self.notSupported {
            guard startTLS(client) else { return }
        }
        guard let request = readMessage(client) else { return }
        let arrival: Arrival = switch answer.flag {
        case Self.notSupported: .plain
        case Self.off: .loginEncrypted
        default: .encrypted
        }
        lock.withLock {
            arrived.append(arrival)
            named.append(Self.serverName(request))
        }
        if arrival == .loginEncrypted { client.endTLS() }
        if case .refused = login {
            send(client, Self.message(0xAA, 18456, severity: 14, Self.refusal) + Self.done(error: true))
            return
        }
        var accepted: [UInt8] = [1, 0x73, 0x0B, 0, 3, 4]
        accepted += Self.text("stub")
        accepted += [16, 0, 0x10, 0]
        var welcome = Self.token(0xAD, accepted)
        if case .sentOn(let port) = login { welcome += Self.routing(to: port) }
        send(client, welcome + Self.done())

        while let batch = readMessage(client) {
            if answersSessionShort, batch.firstRange(of: Self.text("@@SPID")) != nil {
                send(client, Self.row + Self.done())
                continue
            }
            switch script?(Self.string(batch)) {
            case nil:
                break
            case .rows(let rows):
                send(client, Self.result(rows) + Self.done())
                continue
            case .lockTimeout:
                send(client, Self.message(0xAA, 1222, severity: 16, Self.lockedOut) + Self.done(error: true))
                continue
            case .failure:
                send(client, Self.message(0xAA, 208, severity: 16, Self.missingObject) + Self.done(error: true))
                continue
            }
            let order = Order.allCases.first { batch.firstRange(of: Self.text($0.rawValue)) != nil }
            switch order {
            case nil:
                send(client, Self.done())
            case .fail:
                send(client, Self.message(0xAA, 208, severity: 16, Self.missingObject) + Self.done(error: true))
            case .close:
                return
            case .reset:
                // Closing with a linger time of 0 sends RST instead of FIN.
                var linger = Darwin.linger(l_onoff: 1, l_linger: 0)
                setsockopt(client.descriptor, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout<Darwin.linger>.size))
                return
            case .noticeThenClose:
                send(client, Self.message(0xAB, 50000, severity: 5, Self.notice), isLast: false)
                return
            case .errorThenClose:
                send(client, Self.message(0xAA, 596, severity: 21, Self.killed), isLast: false)
                return
            case .kill:
                send(client, Self.kill)
                return
            case .rowThenKill:
                send(client, Self.row + Self.kill)
                return
            case .failThenKill:
                let failure = Self.message(0xAA, 208, severity: 16, Self.missingObject) + Self.done(error: true, more: true)
                send(client, failure + Self.kill)
                return
            case .rowThenClose:
                send(client, Self.row, isLast: false)
                return
            case .rowThenError:
                send(client, Self.row + Self.message(0xAA, 2020, severity: 16, Self.unresolved) + Self.done(error: true))
            case .answerThenClose:
                send(client, Self.done())
                return
            }
        }
    }

    /// The server name in a LOGIN7 message: at 52 its offset in bytes, then
    /// its length in characters of two bytes, each number in two bytes
    /// (https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tds/773a62b6-ee89-4c02-9e5e-344882630aac).
    private static func serverName(_ request: [UInt8]) -> String? {
        guard request.count >= 56 else { return nil }
        let start = Int(request[52]) | Int(request[53]) << 8
        let count = Int(request[54]) | Int(request[55]) << 8
        guard start + 2 * count <= request.count else { return nil }
        let units = (0..<count).map { index -> UInt16 in
            let at = start + 2 * index
            return UInt16(request[at]) | UInt16(request[at + 1]) << 8
        }
        return String(decoding: units, as: UTF16.self)
    }

    // MARK: - Encryption

    /// The values of ENCRYPTION in PRELOGIN
    /// (https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tds/60f56408-0188-4cd5-8b90-25c6f2423868).
    private static let off: UInt8 = 0
    private static let on: UInt8 = 1
    private static let notSupported: UInt8 = 2
    private static let required: UInt8 = 3

    /// The answer of the table there, for what the client asked.
    private static func encryptionFlag(_ encryption: Encryption, asked: UInt8) -> (flag: UInt8, hangsUp: Bool) {
        switch encryption {
        case .none, .closedWhenAsked:
            return (notSupported, false)
        case .offered:
            return (asked, false)
        case .loginOnly:
            return (asked == notSupported ? notSupported : off, false)
        case .forced:
            return (asked == on ? on : required, asked == notSupported)
        }
    }

    /// The value of the option ENCRYPTION, 1, in the client's PRELOGIN. Each
    /// option has its number, then the offset and the length of its value in
    /// two bytes each; 0xFF ends the list.
    private static func askedEncryption(_ hello: [UInt8]) -> UInt8 {
        var index = 0
        while index + 4 < hello.count, hello[index] != 0xFF {
            let offset = Int(hello[index + 1]) << 8 | Int(hello[index + 2])
            if hello[index] == 1, offset < hello.count { return hello[offset] }
            index += 5
        }
        return notSupported
    }

    /// The handshake travels in packets of the type PRELOGIN, and what
    /// follows it is TLS from the first byte.
    private func startTLS(_ client: Client) -> Bool {
        guard let tls = makeTLS() else { return false }
        while !tls.isHandshakeDone {
            guard let message = readMessage(client), (try? tls.receive(message)) != nil,
                  let answer = try? tls.output() else {
                tls.close()
                return false
            }
            if !answer.isEmpty { send(client, answer, type: 0x12) }
        }
        client.startTLS(tls)
        return true
    }

    private func makeTLS() -> TLSServerEnd? {
        switch encryption {
        case .none, .closedWhenAsked:
            return nil
        case .offered(let certPath, let keyPath), .loginOnly(let certPath, let keyPath), .forced(let certPath, let keyPath):
            return try? TLSServerEnd(certPath: certPath, keyPath: keyPath)
        }
    }

    /// One connection, read and written through TLS while it has one.
    private final class Client {
        let descriptor: Int32
        private var tls: TLSServerEnd?
        /// Decrypted, and not read yet.
        private var decrypted: [UInt8] = []

        init(_ descriptor: Int32) { self.descriptor = descriptor }

        func startTLS(_ tls: TLSServerEnd) { self.tls = tls }

        func endTLS() {
            tls?.close()
            tls = nil
        }

        func close() {
            endTLS()
            Darwin.close(descriptor)
        }

        func read(_ count: Int) -> [UInt8]? {
            var bytes = decrypted
            while bytes.count < count {
                // Without TLS no more than asked for, so nothing is left over.
                let limit = tls == nil ? count - bytes.count : 16_384
                guard var received = receive(upTo: limit) else { return nil }
                if let session = tls {
                    guard let plain = try? session.receive(received) else { return nil }
                    received = plain
                }
                bytes += received
            }
            decrypted = Array(bytes.dropFirst(count))
            return Array(bytes.prefix(count))
        }

        private func receive(upTo limit: Int) -> [UInt8]? {
            var bytes = [UInt8](repeating: 0, count: limit)
            let got = bytes.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, limit, 0) }
            return got > 0 ? Array(bytes.prefix(got)) : nil
        }

        func write(_ bytes: [UInt8]) {
            var sent = bytes
            if let tls { sent = (try? tls.encrypt(bytes)) ?? [] }
            _ = sent.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
        }
    }

    // MARK: - Packets

    /// The bytes of the client's next message without the packet headers, nil
    /// at the end of the connection.
    private func readMessage(_ client: Client) -> [UInt8]? {
        var message: [UInt8] = []
        while true {
            guard let header = client.read(8) else { return nil }
            let length = Int(header[2]) << 8 | Int(header[3])
            guard length >= 8, let body = client.read(length - 8) else { return nil }
            message += body
            if header[1] & 1 != 0 { return message }
        }
    }

    /// One packet of a server's answer.
    private func send(_ client: Client, _ body: [UInt8], isLast: Bool = true, type: UInt8 = 4) {
        let length = body.count + 8
        var packet: [UInt8] = [type, isLast ? 1 : 0, UInt8(length >> 8), UInt8(length & 0xFF), 0, 0, 1, 0]
        packet += body
        client.write(packet)
    }

    // MARK: - Tokens

    private static func text(_ string: String) -> [UInt8] {
        string.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
    }

    /// The headers in front of the text have an even length, so it can still
    /// be found behind them.
    private static func string(_ batch: [UInt8]) -> String {
        String(decoding: stride(from: 0, to: batch.count - 1, by: 2).map { UInt16(batch[$0]) | UInt16(batch[$0 + 1]) << 8 }, as: UTF16.self)
    }

    private static func bytes(_ value: Int, _ count: Int) -> [UInt8] {
        (0..<count).map { UInt8((value >> (8 * $0)) & 0xFF) }
    }

    private static func token(_ type: UInt8, _ body: [UInt8]) -> [UInt8] {
        var token = [type]
        token += bytes(body.count, 2)
        token += body
        return token
    }

    /// ENVCHANGE of the type 20: the protocol TCP, the port and the host, and
    /// an old value that is empty
    /// (https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tds/2b3eb7e5-d43d-4d1b-bf4d-76b9e3afc791).
    private static func routing(to port: Int) -> [UInt8] {
        let host = "127.0.0.1"
        var place: [UInt8] = [0]
        place += bytes(port, 2)
        place += bytes(host.utf16.count, 2)
        place += text(host)
        var change: [UInt8] = [20]
        change += bytes(place.count, 2)
        change += place
        change += [0, 0]
        return token(0xE3, change)
    }

    /// `more` says that the answer to another statement of the batch follows.
    private static func done(error: Bool = false, more: Bool = false) -> [UInt8] {
        var token: [UInt8] = [0xFD, (error ? 2 : 0) | (more ? 1 : 0), 0, 0, 0]
        token += bytes(0, 8)
        return token
    }

    /// One INT column "n", then the row 1.
    private static var row: [UInt8] {
        var result: [UInt8] = [0x81, 1, 0, 0, 0, 0, 0, 0, 0, 0x38, 1]
        result += text("n")
        result += [0xD1, 1, 0, 0, 0]
        return result
    }

    /// The columns "c", each of the type of its first value that is not NULL,
    /// then the rows. It has to fit into one packet
    /// (https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tds/58880b9f-381c-43b2-bf8b-0727a98c4f4c).
    private static func result(_ rows: [[BerryValue]]) -> [UInt8] {
        guard let first = rows.first else { return [] }
        let kinds = first.indices.map { index in rows.lazy.map { $0[index] }.first { $0 != .null } ?? .int(0) }
        var result: [UInt8] = [0x81] + bytes(first.count, 2)
        for kind in kinds {
            result += [0, 0, 0, 0, 1, 0]
            switch kind {
            case .text: result += [0xE7] + bytes(8000, 2) + [9, 4, 0xD0, 0, 0x34]
            case .bytes: result += [0xA5] + bytes(8000, 2)
            case .bool: result += [0x68, 1]
            default: result += [0x26, 8]
            }
            result += [1] + text("c")
        }
        for row in rows {
            result.append(0xD1)
            for (value, kind) in zip(row, kinds) {
                switch (value, kind) {
                case (.text(let string), _): result += bytes(2 * string.utf16.count, 2) + text(string)
                case (.bytes(let data), _): result += bytes(data.count, 2) + Array(data)
                case (.bool(let flag), _): result += [1, flag ? 1 : 0]
                case (.int(let number), _): result += [8] + bytes(Int(number), 8)
                case (_, .text), (_, .bytes): result += [0xFF, 0xFF]
                default: result.append(0)
                }
            }
        }
        return result
    }

    private static var kill: [UInt8] { message(0xAA, 596, severity: 21, killed) + done(error: true) }

    /// An ERROR (0xAA) or INFO (0xAB) token.
    private static func message(_ type: UInt8, _ number: Int, severity: UInt8, _ message: String) -> [UInt8] {
        var body = bytes(number, 4)
        body += [1, severity]
        body += bytes(message.utf16.count, 2)
        body += text(message)
        // The server's name with its length, no procedure, line 1.
        body += [4]
        body += text("stub")
        body += [0]
        body += bytes(1, 4)
        return token(type, body)
    }
}
