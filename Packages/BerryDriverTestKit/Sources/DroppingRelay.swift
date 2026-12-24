import Foundation
import Network

/// How `DroppingRelay` ends the connections it carries.
public enum RelayDrop: Sendable {
    /// Each socket ends with FIN, as when the far end closes it.
    case close
    /// Each socket ends with RST, as when the far end resets it.
    case reset
}

/// A TCP relay on the loopback interface to a test server that can drop
/// every connection it carries at once, as a network failure does: the
/// client's socket ends with no message from the server first.
public final class DroppingRelay: @unchecked Sendable {
    private let queue = DispatchQueue(label: "berrydb.test.dropping-relay")
    private let listener: NWListener
    private let target: NWEndpoint
    /// Touched on `queue` only, after `start()` sets it.
    private var ready: CheckedContinuation<Void, Error>?
    /// Touched on `queue` only.
    private var carried: [NWConnection] = []
    /// Touched on `queue` only.
    private var requests = 0
    /// What the server has sent and the client has not got, nil while
    /// everything is handed on. Touched on `queue` only.
    private var heldAnswers: [@Sendable () -> Void]?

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

    public func drop(_ drop: RelayDrop) {
        queue.sync {
            for connection in carried {
                switch drop {
                case .close: connection.cancel()
                case .reset: connection.forceCancel()
                }
            }
            carried.removeAll()
        }
    }

    /// Keeps what the server sends from now on until `releaseAnswers()`, as
    /// a slow network does for a while.
    public func holdAnswers() {
        queue.sync { heldAnswers = heldAnswers ?? [] }
    }

    public func releaseAnswers() {
        queue.sync {
            for send in heldAnswers ?? [] { send() }
            heldAnswers = nil
        }
    }

    /// How often clients have sent something.
    public var requestCount: Int { queue.sync { requests } }

    public func stop() {
        drop(.close)
        listener.cancel()
    }

    private func resumeReady(throwing error: Error?) {
        guard let continuation = ready else { return }
        ready = nil
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }

    private func accept(_ client: NWConnection) {
        let server = NWConnection(to: target, using: .tcp)
        carried += [client, server]
        client.start(queue: queue)
        server.start(queue: queue)
        relay(from: client, to: server)
        relay(from: server, to: client, isAnswer: true)
    }

    private func relay(from source: NWConnection, to sink: NWConnection, isAnswer: Bool = false) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
            if let data, !data.isEmpty {
                let send: @Sendable () -> Void = { sink.send(content: data, completion: .contentProcessed { _ in }) }
                if !isAnswer { requests += 1 }
                if isAnswer, heldAnswers != nil { heldAnswers?.append(send) } else { send() }
            }
            guard !isComplete, error == nil else {
                sink.cancel()
                source.cancel()
                return
            }
            relay(from: source, to: sink, isAnswer: isAnswer)
        }
    }
}
