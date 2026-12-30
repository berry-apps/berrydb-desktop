import BerryDataSourceKit
import BerryDriverKit
import Foundation
import Testing

@testable import BerryDriverMongo

/// A stand-in socket for commands that overlap. It has one byte stream of
/// replies and gives the next bytes to the read that was asked for first,
/// and a reply arrives `replyDelay` after its request, which leaves a
/// second caller time to send before the first reply is read.
/// `MongoStubTransport` answers inside `send` and its `receive` never
/// waits, so two callers cannot overlap on it.
///
/// A read that asks for more bytes than every reply still holds fails
/// instead of waiting: a client that takes part of another caller's reply
/// for a header reads a length no reply will ever fill.
final class MongoQueuedReplyTransport: MongoTransport, @unchecked Sendable {
    typealias Handler = @Sendable (BerryDocument) -> BerryDocument

    private let lock = NSLock()
    private let handler: Handler
    private let replyDelay: Duration
    /// Replies the server has not sent yet, oldest first.
    private var pendingReplies: [[UInt8]] = []
    /// Reply bytes that arrived and no read has taken.
    private var stream: [UInt8] = []
    private var readers: [(count: Int, continuation: CheckedContinuation<Data, Error>)] = []
    /// Bytes of every reply, arrived or not, that no read has taken.
    private var unreadReplyBytes = 0
    private var _requests: [BerryDocument] = []
    private var _overlappingSends = 0

    init(replyDelay: Duration = .milliseconds(50), handler: @escaping Handler) {
        self.replyDelay = replyDelay
        self.handler = handler
    }

    var requests: [BerryDocument] {
        lock.lock(); defer { lock.unlock() }
        return _requests
    }

    /// Requests sent while part of an earlier reply was still unread.
    var overlappingSends: Int {
        lock.lock(); defer { lock.unlock() }
        return _overlappingSends
    }

    func connect() async throws {}

    func send(_ data: Data) async throws {
        let request = try MongoOpMsg.decodeReply([UInt8](data))
        record(request, reply: [UInt8](MongoOpMsg.encodeRequest(requestID: 1, body: handler(request))))
        Task { [replyDelay] in
            try? await Task.sleep(for: replyDelay)
            self.resume(self.deliverOldestReply())
        }
    }

    func receive(exactly count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            resume(addReader(count, continuation))
        }
    }

    func close() async {}

    private typealias Served = [(continuation: CheckedContinuation<Data, Error>, result: Result<Data, Error>)]

    private func record(_ request: BerryDocument, reply: [UInt8]) {
        lock.lock(); defer { lock.unlock() }
        _requests.append(request)
        if unreadReplyBytes > 0 { _overlappingSends += 1 }
        unreadReplyBytes += reply.count
        pendingReplies.append(reply)
    }

    /// The oldest reply, not the caller's own: replies arrive in request
    /// order whichever timer fires first.
    private func deliverOldestReply() -> Served {
        lock.lock(); defer { lock.unlock() }
        stream.append(contentsOf: pendingReplies.removeFirst())
        return serveReaders()
    }

    private func addReader(_ count: Int, _ continuation: CheckedContinuation<Data, Error>) -> Served {
        lock.lock(); defer { lock.unlock() }
        readers.append((count, continuation))
        return serveReaders()
    }

    private func serveReaders() -> Served {
        var served: Served = []
        while let reader = readers.first, stream.count >= reader.count {
            readers.removeFirst()
            served.append((reader.continuation, .success(Data(stream.prefix(reader.count)))))
            stream.removeFirst(reader.count)
            unreadReplyBytes -= reader.count
        }
        if pendingReplies.isEmpty {
            for reader in readers {
                served.append((reader.continuation, .failure(DataSourceError.connectionLost(
                    "wanted \(reader.count) bytes, the replies hold \(stream.count)"
                ))))
            }
            readers = []
        }
        return served
    }

    private func resume(_ served: Served) {
        for reader in served { reader.continuation.resume(with: reader.result) }
    }
}

/// One connection carries one request and its reply at a time. The cases
/// start commands that overlap, as a sidebar refresh and a grid reload do
/// after a write, and check that each caller reads its own reply.
@Suite("MongoWireClient — overlapping commands", .timeLimit(.minutes(5)))
struct MongoWireClientRoundTripTests {
    /// Echoes the command's `ping` value, and refuses a command named `fail`.
    private static let echo: MongoQueuedReplyTransport.Handler = { request in
        if request["fail"] != nil {
            return .object([("ok", .double(0)), ("errmsg", .string("refused"))])
        }
        return okReply([("echo", request["ping"] ?? .null)])
    }

    private func connectedClient(_ transport: MongoQueuedReplyTransport) async throws -> MongoWireClient {
        let config = ConnectionConfig(driver: .mongodb, name: "test", host: "stub-host", port: 27017)
        let client = try MongoWireClient(config: config, transport: transport)
        try await client.connect()
        return client
    }

    private func ping(_ client: MongoWireClient, _ value: Int64) async throws -> BerryDocument {
        try await client.runCommand(.object([("ping", .int(value))]), database: "admin")
    }

    /// Waits until the transport has taken `count` requests, so the next
    /// command starts while that request's reply is still on its way.
    private func waitForRequests(_ count: Int, on transport: MongoQueuedReplyTransport) async {
        while transport.requests.count < count { await Task.yield() }
    }

    @Test func overlappingCommandsEachReadTheirOwnReply() async throws {
        let transport = MongoQueuedReplyTransport(handler: Self.echo)
        let client = try await connectedClient(transport)

        async let first = ping(client, 1)
        async let second = ping(client, 2)
        let replies = try await [first, second]

        #expect(replies[0]["echo"] == .int(1))
        #expect(replies[1]["echo"] == .int(2))
        #expect(transport.overlappingSends == 0)
    }

    @Test func aCommandTheServerRefusesLetsTheNextOneRun() async throws {
        let transport = MongoQueuedReplyTransport(handler: Self.echo)
        let client = try await connectedClient(transport)

        let refused = Task { try await client.runCommand(.object([("fail", .int(1))]), database: "admin") }
        await waitForRequests(2, on: transport)
        let following = Task { try await ping(client, 2) }

        do {
            _ = try await refused.value
            Issue.record("The refused command returned a reply")
        } catch DataSourceError.queryFailed(let message) {
            #expect(message == "refused")
        }
        #expect(try await following.value["echo"] == .int(2))
        #expect(transport.overlappingSends == 0)
    }

    /// A caller cancelled while it waits keeps its place: the commands
    /// behind it still run, each with its own reply.
    @Test func aCallerCancelledWhileWaitingDoesNotHoldUpTheOnesBehindIt() async throws {
        let transport = MongoQueuedReplyTransport(handler: Self.echo)
        let client = try await connectedClient(transport)

        let inFlight = Task { try await ping(client, 1) }
        await waitForRequests(2, on: transport)
        let cancelled = Task { try await ping(client, 2) }
        cancelled.cancel()
        let behind = Task { try await ping(client, 3) }

        #expect(try await inFlight.value["echo"] == .int(1))
        #expect(try await behind.value["echo"] == .int(3))
        _ = try? await cancelled.value
        #expect(transport.overlappingSends == 0)
    }

    /// The `$out` stage would write although nobody waits for it any more.
    @Test func anAggregationCancelledWhileWaitingIsNotSent() async throws {
        let transport = MongoQueuedReplyTransport(handler: Self.echo)
        let client = try await connectedClient(transport)

        let inFlight = Task { try await ping(client, 1) }
        await waitForRequests(2, on: transport)
        let cancelled = Task {
            try await client.aggregate(
                database: "shop", collection: "orders", pipeline: [.object([("$out", .string("copy"))])], batchSize: 10
            )
        }
        cancelled.cancel()
        let behind = Task { try await ping(client, 3) }

        #expect(try await inFlight.value["echo"] == .int(1))
        #expect(try await behind.value["echo"] == .int(3))
        await #expect(throws: DataSourceError.self) { _ = try await cancelled.value }
        let sent = transport.requests.filter { $0["aggregate"] != nil }
        #expect(sent.isEmpty)
    }

    /// A page is stopped on the server by its tag, which finds nothing while
    /// the page still waits here.
    @Test func aPageCancelledWhileWaitingIsNotSent() async throws {
        // Long enough for the reader to go before the turn of the page.
        let transport = MongoQueuedReplyTransport(replyDelay: .milliseconds(500), handler: Self.echo)
        let config = ConnectionConfig(driver: .mongodb, name: "test", host: "stub-host", port: 27017)
        let connection = try MongoConnection(config: config, transport: transport)
        try await connection.open()

        let inFlight = Task { try await ping(connection.client, 1) }
        await waitForRequests(2, on: transport)
        let page = connection.page(DocumentPageRequest(collection: "orders", size: 10))
        let cancelled = Task { for try await _ in page {} }
        cancelled.cancel()
        _ = await cancelled.result
        let behind = Task { try await ping(connection.client, 3) }

        #expect(try await inFlight.value["echo"] == .int(1))
        #expect(try await behind.value["echo"] == .int(3))
        let sent = transport.requests.filter { $0["find"] != nil }
        #expect(sent.isEmpty)
    }
}
