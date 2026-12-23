import Foundation
import Network

/// A TCP relay to a MySQL server that stops the first COM_STMT_EXECUTE it
/// carries until `release()`. The server has then prepared the statement
/// and waits for the client, a gap one round trip wide that nothing on the
/// server can hold open. Other connections pass, so a cancel sent on a
/// second connection reaches the server in that gap.
///
/// It reads the packets, so clients connect through it without TLS.
public final class MySQLExecuteRelay: @unchecked Sendable {
    /// One client and the server connection opened for it. Used on `queue`
    /// only.
    private final class Pair: @unchecked Sendable {
        let client: NWConnection
        let server: NWConnection
        var unread = Data()
        var asksProcessList = false

        init(client: NWConnection, server: NWConnection) {
            self.client = client
            self.server = server
        }
    }

    private let queue = DispatchQueue(label: "berrydb.test.mysql-execute-relay")
    private let listener: NWListener
    private let target: NWEndpoint
    /// The fields below are used on `queue` only, after `start()` sets
    /// `ready`.
    private var ready: CheckedContinuation<Void, Error>?
    private var pairs: [Pair] = []
    private var stopped: Pair?
    private var released = false
    private var answers = 0

    public init(host: String, port: Int) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        target = .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: UInt16(port))!)
    }

    /// Starts listening and returns the port the relay listens on.
    public func start() async throws -> Int {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            ready = continuation
            listener.newConnectionHandler = { [self] client in accept(client) }
            listener.stateUpdateHandler = { [self] state in
                switch state {
                case .ready: resumeReady(throwing: nil)
                case .failed(let error): resumeReady(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        return Int(listener.port!.rawValue)
    }

    /// Whether a COM_STMT_EXECUTE is being held.
    public var isHolding: Bool { queue.sync { stopped != nil } }

    /// How many reads of the process list the server has answered through
    /// the relay.
    public var processListAnswers: Int { queue.sync { answers } }

    /// Lets the held command, and every later one, pass.
    public func release() {
        queue.sync {
            released = true
            guard let pair = stopped else { return }
            stopped = nil
            forward(pair)
        }
    }

    public func stop() {
        queue.sync {
            for pair in pairs {
                pair.client.cancel()
                pair.server.cancel()
            }
            pairs.removeAll()
        }
        listener.cancel()
    }

    private func resumeReady(throwing error: Error?) {
        guard let continuation = ready else { return }
        ready = nil
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }

    private func accept(_ client: NWConnection) {
        let pair = Pair(client: client, server: NWConnection(to: target, using: .tcp))
        pairs.append(pair)
        pair.client.start(queue: queue)
        pair.server.start(queue: queue)
        receiveFromClient(pair)
        receiveFromServer(pair)
    }

    private func receiveFromClient(_ pair: Pair) {
        pair.client.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
            if let data {
                pair.unread.append(data)
                forward(pair)
            }
            guard !isComplete, error == nil else { return close(pair) }
            receiveFromClient(pair)
        }
    }

    private func receiveFromServer(_ pair: Pair) {
        pair.server.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
            if let data, !data.isEmpty {
                pair.client.send(content: data, completion: .contentProcessed { _ in })
                if pair.asksProcessList {
                    pair.asksProcessList = false
                    answers += 1
                }
            }
            guard !isComplete, error == nil else { return close(pair) }
            receiveFromServer(pair)
        }
    }

    private func close(_ pair: Pair) {
        pair.client.cancel()
        pair.server.cancel()
    }

    /// Sends on each whole packet the client has written, up to a command
    /// to hold. A packet is a 3-byte little-endian payload length, a
    /// sequence number, then the payload. A command has sequence number 0
    /// and its first byte says which it is
    /// (https://dev.mysql.com/doc/dev/mysql-server/latest/my__command_8h.html);
    /// the packets of a login have higher ones.
    private func forward(_ pair: Pair) {
        guard stopped !== pair else { return }
        while pair.unread.count >= 4 {
            let header = [UInt8](pair.unread.prefix(4))
            let low = Int(header[0])
            let middle = Int(header[1]) << 8
            let high = Int(header[2]) << 16
            let length = 4 + low + middle + high
            guard pair.unread.count >= length else { return }
            let packet = Data(pair.unread.prefix(length))
            var command: UInt8?
            if header[3] == 0, length > 4 { command = packet[4] }
            if command == 0x17, !released, stopped == nil {
                stopped = pair
                return
            }
            if command == 0x03, String(decoding: packet.dropFirst(5), as: UTF8.self).contains("PROCESSLIST") {
                pair.asksProcessList = true
            }
            pair.unread = Data(pair.unread.dropFirst(length))
            pair.server.send(content: packet, completion: .contentProcessed { _ in })
        }
    }
}
