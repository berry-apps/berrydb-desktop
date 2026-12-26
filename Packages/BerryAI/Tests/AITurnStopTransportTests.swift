import Foundation
import Testing

@testable import BerryAI

/// What reaches the server when a turn is stopped: one request that names
/// the turn, then the end of its stream. The server is a stub that keeps the
/// answer open and records what it receives, in order.
@Suite("Stopping a turn on the server", .timeLimit(.minutes(2)))
struct AITurnStopTransportTests {
    private static let turnID = "0f6c1d9e-2b7a-4c55-9d0b-7a3f1e5c8b21"
    private static let partialAnswer = """
    event: turn.started
    data: {"thread_id":"thread-1","turn_id":"\(turnID)"}

    event: message.delta
    data: {"thread_id":"thread-1","text":"Two"}


    """

    @Test func aStopAsksTheServerAndThenClosesTheStream() async throws {
        let server = TurnServer()
        let client = server.client()
        let reader = Reader(client)
        try #require(await server.saw { reader.events == 1 })

        await client.stopTurn(threadID: "thread-1")?.value

        #expect(await server.saw { server.log.count == 3 })
        #expect(server.log == ["message", "cancel", "closed"])
        let request = try #require(server.cancelRequests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path == "/v1/agent/threads/thread-1/turns/\(Self.turnID)/cancel")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer token")
        await reader.end()
        #expect(reader.error == nil, "the end of a stopped stream is not an error")
    }

    /// Whatever the server answers, the stream is closed, and that stops the
    /// turn on a server without the endpoint.
    @Test(arguments: [404, 405, 401, 503])
    func cancelFallsBackWhenServerLacksEndpoint(status: Int) async throws {
        let server = TurnServer()
        server.cancelAnswer = .status(status)
        let client = server.client()
        let reader = Reader(client)
        try #require(await server.saw { reader.events == 1 })

        await client.stopTurn(threadID: "thread-1")?.value

        #expect(await server.saw { server.log.last == "closed" })
        #expect(server.log == ["message", "cancel", "closed"])
        await reader.end()
        #expect(reader.error == nil)
        #expect(server.reauthentications == 0, "a new token would not be the turn's")
    }

    @Test func severalStopsSendOneRequest() async throws {
        let server = TurnServer()
        let client = server.client()
        let reader = Reader(client)
        try #require(await server.saw { reader.events == 1 })

        let first = client.stopTurn(threadID: "thread-1")
        let second = client.stopTurn(threadID: "thread-1")
        reader.cancel()
        await first?.value
        await second?.value

        #expect(await server.saw { server.log.last == "closed" })
        #expect(server.log == ["message", "cancel", "closed"])
    }

    /// The panel gives a stream up in more ways than Stop: the task that
    /// reads it can be cancelled.
    @Test func cancellingTheReaderStopsTheTurn() async throws {
        let server = TurnServer()
        let reader = Reader(server.client())
        try #require(await server.saw { reader.events == 1 })

        reader.cancel()

        #expect(await server.saw { server.log.last == "closed" })
        #expect(server.log == ["message", "cancel", "closed"])
    }

    /// The server knows a turn by the token that started it, and that token
    /// can be replaced while the turn runs.
    @Test func theCancelCarriesTheTokenTheServerAccepted() async throws {
        let server = TurnServer()
        server.acceptedToken = "second"
        let client = server.client(tokens: ["first", "second", "third"])
        let reader = Reader(client)
        try #require(await server.saw { reader.events == 1 })

        await client.stopTurn(threadID: "thread-1")?.value

        #expect(server.cancelRequests.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer second"])
    }

    @Test func aServerThatNeverAnswersDelaysTheCloseOnlyByTheLimit() async throws {
        let server = TurnServer()
        server.cancelAnswer = .never
        var client = server.client()
        client.stopLimit = 1
        let reader = Reader(client)
        try #require(await server.saw { reader.events == 1 })

        await client.stopTurn(threadID: "thread-1")?.value

        #expect(await server.saw { server.log.contains("closed") })
        #expect(server.log.first == "message")
        #expect(server.cancelRequests.count == 1)
    }

    /// The token must not follow a redirect to a server the turn does not
    /// run on.
    @Test func aRedirectedCancelIsNotFollowed() async throws {
        let elsewhere = TurnServer()
        let server = TurnServer()
        server.cancelAnswer = .redirect(elsewhere.baseURL.appendingPathComponent("cancel"))
        let client = server.client()
        let reader = Reader(client)
        try #require(await server.saw { reader.events == 1 })

        await client.stopTurn(threadID: "thread-1")?.value

        #expect(await server.saw { server.log.last == "closed" })
        #expect(elsewhere.log.isEmpty)
    }

    // MARK: - Nothing to ask for

    @Test func aTurnWhoseAnswerIsCompleteIsNotCancelled() async throws {
        let server = TurnServer()
        server.body = Self.partialAnswer + """
        event: message.complete
        data: {"thread_id":"thread-1","total_tokens":3}


        """
        let client = server.client()
        let reader = Reader(client)
        try #require(await server.saw { reader.events == 2 })

        await client.stopTurn(threadID: "thread-1")?.value

        #expect(await server.saw { server.log.last == "closed" })
        #expect(server.log == ["message", "closed"])
    }

    @Test func aSubAgentsCompletionDoesNotEndTheTurn() async throws {
        let server = TurnServer()
        server.body = Self.partialAnswer + """
        event: message.complete
        data: {"thread_id":"thread-1-sub-1","total_tokens":3}


        """
        let client = server.client()
        let reader = Reader(client)
        try #require(await server.saw { reader.events == 2 })

        await client.stopTurn(threadID: "thread-1")?.value

        #expect(server.log.prefix(2) == ["message", "cancel"])
    }

    /// Until the response arrives there is no turn to name. The server stops
    /// a turn whose client has gone.
    @Test func aStopBeforeTheTurnIsKnownClosesTheRequest() async throws {
        let server = TurnServer()
        server.answersMessages = false
        let client = server.client()
        let reader = Reader(client)
        try #require(await server.saw { server.log == ["message"] })

        await client.stopTurn(threadID: "thread-1")?.value

        #expect(await server.saw { server.log.count == 2 })
        #expect(server.log == ["message", "closed"])
        await reader.end()
        #expect(reader.error == nil)
    }

    /// The turn's id comes from the server and becomes part of a path.
    @Test(arguments: ["../../../v1/account", "", "a b", String(repeating: "a", count: 65)])
    func anUnusableTurnIDIsNotSent(id: String) async throws {
        let server = TurnServer()
        server.turnID = id
        let client = server.client()
        let reader = Reader(client)
        try #require(await server.saw { reader.events == 1 })

        await client.stopTurn(threadID: "thread-1")?.value

        #expect(await server.saw { server.log.last == "closed" })
        #expect(server.log == ["message", "closed"])
    }

    @Test func onlyTheNamedThreadsStreamIsStopped() async throws {
        let server = TurnServer()
        let client = server.client()
        let reader = Reader(client)
        try #require(await server.saw { reader.events == 1 })

        #expect(client.stopTurn(threadID: "thread-2") == nil)
        #expect(server.log == ["message"])
        reader.cancel()
    }

    // MARK: - Stubs

    /// Reads one turn the way the session does.
    private final class Reader: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var thrown: (any Error)?
        private var task: Task<Void, Never>?

        var events: Int { lock.withLock { count } }
        var error: (any Error)? { lock.withLock { thrown } }

        init(_ client: AIClient) {
            let stream = client.postMessage(threadID: "thread-1", text: "how many tables?", tools: [])
            task = Task { [weak self] in
                do {
                    for try await _ in stream { self?.countEvent() }
                } catch {
                    self?.fail(error)
                }
            }
        }

        private func countEvent() { lock.withLock { count += 1 } }
        private func fail(_ error: any Error) { lock.withLock { thrown = error } }
        func cancel() { task?.cancel() }
        func end() async { await task?.value }
    }

    private final class TurnServer: @unchecked Sendable {
        enum CancelAnswer {
            case status(Int)
            case redirect(URL)
            case never
        }

        private let lock = NSLock()
        private var entries: [String] = []
        private var cancels: [URLRequest] = []
        private var refreshes = 0

        let baseURL: URL
        var body = AITurnStopTransportTests.partialAnswer
        var turnID = AITurnStopTransportTests.turnID
        var cancelAnswer = CancelAnswer.status(202)
        var answersMessages = true
        var acceptedToken = "token"

        var log: [String] { lock.withLock { entries } }
        var cancelRequests: [URLRequest] { lock.withLock { cancels } }
        var reauthentications: Int { lock.withLock { refreshes } }

        init() {
            let host = "\(UUID().uuidString.lowercased()).test"
            baseURL = URL(string: "http://\(host)/")!
            TurnServerProtocol.add(self, host: host)
        }

        /// A client whose token moves on to the next of `tokens` each time
        /// it signs in again, and once more when the message was accepted.
        ///
        /// Its limit for a stop is long, so that a slow machine does not give
        /// up on a request the stub is about to answer.
        func client(tokens: [String] = ["token"]) -> AIClient {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [TurnServerProtocol.self]
            var client = AIClient(
                baseURL: baseURL,
                token: { [self] in
                    lock.withLock {
                        let accepted = entries.contains("message") ? 1 : 0
                        return tokens[min(refreshes + accepted, tokens.count - 1)]
                    }
                },
                reauthenticate: { [self] in lock.withLock { refreshes += 1 } },
                session: URLSession(configuration: config)
            )
            client.stopLimit = 30
            return client
        }

        func note(_ entry: String) { lock.withLock { entries.append(entry) } }

        func noteCancel(_ request: URLRequest) {
            lock.withLock {
                entries.append("cancel")
                cancels.append(request)
            }
        }

        /// Waits until `condition` holds; the limit only turns a hang into a
        /// failure.
        func saw(_ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(150)
            while !condition() {
                guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            return true
        }
    }

    private final class TurnServerProtocol: URLProtocol, @unchecked Sendable {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var servers: [String: TurnServer] = [:]
        private var holdsMessage = false

        static func add(_ server: TurnServer, host: String) {
            lock.withLock { servers[host] = server }
        }

        private static func server(for request: URLRequest) -> TurnServer? {
            guard let host = request.url?.host else { return nil }
            return lock.withLock { servers[host] }
        }

        override class func canInit(with request: URLRequest) -> Bool { server(for: request) != nil }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let server = Self.server(for: request), let url = request.url else { return }
            guard url.path.hasSuffix("/messages") else {
                server.noteCancel(request)
                return answerCancel(server, url: url)
            }
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer \(server.acceptedToken)" else {
                return finish(url: url, status: 401)
            }
            holdsMessage = true
            server.note("message")
            guard server.answersMessages else { return }
            let headers = ["Content-Type": "text/event-stream", "X-BerryDB-Turn-Id": server.turnID]
            client?.urlProtocol(self, didReceive: response(url, 200, headers), cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(server.body.utf8))
        }

        private func answerCancel(_ server: TurnServer, url: URL) {
            switch server.cancelAnswer {
            case let .status(status):
                finish(url: url, status: status)
            case let .redirect(target):
                let redirect = response(url, 307, ["Location": target.absoluteString])
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: redirect)
                client?.urlProtocol(self, didReceive: redirect, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
            case .never:
                break
            }
        }

        private func finish(url: URL, status: Int) {
            client?.urlProtocol(self, didReceive: response(url, status, [:]), cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{}".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        private func response(_ url: URL, _ status: Int, _ headers: [String: String]) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        }

        override func stopLoading() {
            guard holdsMessage else { return }
            holdsMessage = false
            Self.server(for: request)?.note("closed")
        }
    }
}
