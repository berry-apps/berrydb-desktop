import Foundation
import Network

/// An AI gateway on 127.0.0.1 whose answers never finish: each message gets a
/// few words and an open stream, or the whole `answer` it was started with.
/// It records, in order, the messages, the
/// cancel requests and the moment the client closes a message's connection.
/// Every other endpoint answers 404, which the client treats as an empty
/// result. Declared `@unchecked Sendable` because whether `NWListener` is
/// `Sendable` depends on the SDK; every stored property is immutable and the
/// log locks itself.
final class LoopbackAIServer: @unchecked Sendable {
    static let turnID = "0f6c1d9e-2b7a-4c55-9d0b-7a3f1e5c8b21"

    enum Entry: Equatable {
        case message(thread: String)
        case cancel(path: String, authorization: String?)
        case closed(thread: String)
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Entry] = []
        private var texts: [Data] = []
        let answer: String?
        init(answer: String?) { self.answer = answer }
        var bodies: [Data] { lock.withLock { texts } }
        func append(body: Data) { lock.withLock { texts.append(body) } }
        var entries: [Entry] { lock.withLock { stored } }
        func append(_ entry: Entry) { lock.withLock { stored.append(entry) } }
    }

    private let listener: NWListener
    private let log: Log
    let baseURL: URL

    var entries: [Entry] { log.entries }
    /// The JSON of every message.
    var bodies: [Data] { log.bodies }

    private init(listener: NWListener, log: Log, port: UInt16) {
        self.listener = listener
        self.log = log
        baseURL = URL(string: "http://127.0.0.1:\(port)/")!
    }

    static func start(answer: String? = nil) async throws -> LoopbackAIServer {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let ready = AsyncStream<Bool>.makeStream()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.continuation.yield(true)
            case .failed, .cancelled: ready.continuation.yield(false)
            default: break
            }
        }
        let log = Log(answer: answer)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            receive(on: connection, buffer: Data(), log: log)
        }
        listener.start(queue: .global())
        guard await ready.stream.first(where: { _ in true }) == true, let port = listener.port?.rawValue else {
            listener.cancel()
            throw URLError(.cannotConnectToHost)
        }
        return LoopbackAIServer(listener: listener, log: log, port: port)
    }

    func stop() { listener.cancel() }

    // MARK: - One connection

    private static func receive(on connection: NWConnection, buffer: Data, log: Log) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
            let received = buffer + (data ?? Data())
            if let request = Request(received) {
                answer(request, on: connection, log: log)
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                receive(on: connection, buffer: received, log: log)
            }
        }
    }

    private static func answer(_ request: Request, on connection: NWConnection, log: Log) {
        if request.path.hasSuffix("/cancel") {
            log.append(.cancel(path: request.path, authorization: request.authorization))
            return reply(202, on: connection)
        }
        guard request.path.hasSuffix("/messages") else { return reply(404, on: connection) }
        let thread = request.path.split(separator: "/").dropLast().last.map(String.init) ?? ""
        log.append(body: request.body)
        log.append(.message(thread: thread))
        let response = """
        HTTP/1.1 200 OK\r
        Content-Type: text/event-stream\r
        X-BerryDB-Turn-Id: \(turnID)\r
        X-BerryDB-Capability-Mode: legacy\r
        Connection: close\r
        \r
        event: message.delta
        data: {"thread_id":"\(thread)","text":"Two tab"}


        """
        if let answer = log.answer, let text = try? JSONEncoder().encode(answer) {
            let whole = response.replacingOccurrences(of: "\"Two tab\"", with: String(decoding: text, as: UTF8.self))
                + "event: message.complete\ndata: {\"thread_id\":\"\(thread)\",\"usage\":{\"total_tokens\":1}}\n\n"
            connection.send(content: Data(whole.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in })
        waitForClose(of: connection, thread: thread, log: log)
    }

    private static func waitForClose(of connection: NWConnection, thread: String, log: Log) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { _, _, isComplete, error in
            guard isComplete || error != nil else { return waitForClose(of: connection, thread: thread, log: log) }
            log.append(.closed(thread: thread))
            connection.cancel()
        }
    }

    private static func reply(_ status: Int, on connection: NWConnection) {
        let response = "HTTP/1.1 \(status) \(status == 202 ? "Accepted" : "Not Found")\r\n"
            + "Content-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    /// A request whose headers and body have arrived completely.
    private struct Request {
        let path: String
        let authorization: String?
        let body: Data

        init?(_ data: Data) {
            guard let end = data.range(of: Data("\r\n\r\n".utf8)),
                  let head = String(data: data[data.startIndex..<end.lowerBound], encoding: .utf8)
            else { return nil }
            let lines = head.components(separatedBy: "\r\n")
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...]
                    .trimmingCharacters(in: .whitespaces)
            }
            let length = headers["content-length"].flatMap(Int.init) ?? 0
            guard data.distance(from: end.upperBound, to: data.endIndex) >= length else { return nil }
            path = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            authorization = headers["authorization"]
            body = Data(data[end.upperBound...])
        }
    }
}
