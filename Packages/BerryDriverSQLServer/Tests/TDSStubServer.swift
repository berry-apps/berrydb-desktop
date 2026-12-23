import Darwin
import Foundation

/// A SQL Server as far as a login and statements without a result go, for the
/// ways a connection can end. It speaks TDS 7.3 without encryption
/// (https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tds/)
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
        /// Success, then the end while the client is idle.
        case answerThenClose = "berry_idle_close"
    }

    static let missingObject = "Invalid object name 'nowhere'."
    static let refusal = "Login failed for user 'sa'."
    static let notice = "A notice of the server."
    static let killed = "Cannot continue the execution because the session is in the kill state."

    let port: Int
    private let listener: Int32
    private let login: Login
    private let lock = NSLock()
    private var isStopped = false

    init(login: Login = .accepted) throws {
        self.login = login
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

    private func acceptConnections() {
        while !lock.withLock({ isStopped }) {
            var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&waiting, 1, 50) > 0 else { continue }
            let client = accept(listener, nil, nil)
            guard client >= 0 else { continue }
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            Thread.detachNewThread { [self] in
                serve(client)
                Darwin.close(client)
            }
        }
        Darwin.close(listener)
    }

    // MARK: - One connection

    private func serve(_ client: Int32) {
        switch login {
        case .dropped:
            return
        case .silent:
            while readMessage(client) != nil {}
            return
        case .accepted, .refused:
            break
        }
        guard readMessage(client) != nil else { return }
        // PRELOGIN: the version, and no encryption.
        send(client, [0, 0, 11, 0, 6, 1, 0, 17, 0, 1, 0xFF, 16, 0, 0x10, 0, 0, 0, 2])
        guard readMessage(client) != nil else { return }
        if case .refused = login {
            send(client, Self.message(0xAA, 18456, severity: 14, Self.refusal) + Self.done(error: true))
            return
        }
        var accepted: [UInt8] = [1, 0x73, 0x0B, 0, 3, 4]
        accepted += Self.text("stub")
        accepted += [16, 0, 0x10, 0]
        send(client, Self.token(0xAD, accepted) + Self.done())

        while let batch = readMessage(client) {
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
                setsockopt(client, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout<Darwin.linger>.size))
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
            case .answerThenClose:
                send(client, Self.done())
                return
            }
        }
    }

    /// The bytes of the client's next message without the packet headers, nil
    /// at the end of the connection.
    private func readMessage(_ client: Int32) -> [UInt8]? {
        var message: [UInt8] = []
        while true {
            guard let header = readBytes(client, 8) else { return nil }
            let length = Int(header[2]) << 8 | Int(header[3])
            guard length >= 8, let body = readBytes(client, length - 8) else { return nil }
            message += body
            if header[1] & 1 != 0 { return message }
        }
    }

    private func readBytes(_ client: Int32, _ count: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count)
        var have = 0
        while have < count {
            let got = bytes.withUnsafeMutableBytes { recv(client, $0.baseAddress! + have, count - have, 0) }
            guard got > 0 else { return nil }
            have += got
        }
        return bytes
    }

    /// One packet of a server's answer.
    private func send(_ client: Int32, _ body: [UInt8], isLast: Bool = true) {
        let length = body.count + 8
        var packet: [UInt8] = [4, isLast ? 1 : 0, UInt8(length >> 8), UInt8(length & 0xFF), 0, 0, 1, 0]
        packet += body
        _ = packet.withUnsafeBytes { Darwin.send(client, $0.baseAddress, $0.count, 0) }
    }

    // MARK: - Tokens

    private static func text(_ string: String) -> [UInt8] {
        string.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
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
