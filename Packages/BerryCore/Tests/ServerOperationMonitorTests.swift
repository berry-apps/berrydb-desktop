import BerryDriverKit
import Foundation
import os
import Testing

@testable import BerryCore

@Suite("ServerOperationMonitor", .timeLimit(.minutes(5)))
struct ServerOperationMonitorTests {
    /// A server that runs one operation, and says what it was asked.
    private actor Server: OperationMonitoring {
        nonisolated let id = UUID()
        nonisolated let serverSessionID: ServerSessionID? = ServerSessionID(9)
        var running: [SessionSnapshot]
        var stopped: [ServerSessionID] = []
        var reads = 0
        var isClosed = false
        var isAlive = true
        var failure: DriverError?
        var stopFailure: DriverError?
        /// While it is open no answer comes.
        nonisolated let silence = AsyncStream<Void>.makeStream()

        init(_ running: [SessionSnapshot], isSilent: Bool = false) {
            self.running = running
            if !isSilent { silence.continuation.finish() }
        }

        nonisolated func stopCommand(for id: ServerSessionID) -> String { "stop \(id.text)" }
        func operations(ownConnections: [ServerSessionID: OwnSessionRole], knownAccess: ActivityAccess?) async throws -> ActivitySnapshot {
            reads += 1
            for await _ in silence.stream {}
            if let failure { throw failure }
            return ActivitySnapshot(sessions: running)
        }
        func stopOperation(_ id: ServerSessionID) async throws {
            if let stopFailure { throw stopFailure }
            stopped.append(id)
        }
        func ping() async -> Bool { isAlive }
        func close() async { isClosed = true }

        func now(_ running: [SessionSnapshot]) { self.running = running }
        func failStops(with failure: DriverError) { stopFailure = failure }
        func die() {
            failure = .connectionLost("gone")
            isAlive = false
        }
    }

    private actor Openings {
        var servers: [Server]
        var count = 0
        /// While it is open the first connection does not come.
        nonisolated let wait = AsyncStream<Void>.makeStream()

        init(_ servers: [Server], firstWaits: Bool = false) {
            self.servers = servers
            if !firstWaits { wait.continuation.finish() }
        }

        func next() async throws -> Server {
            count += 1
            guard !servers.isEmpty else { throw DriverError.notConnected }
            let server = servers.removeFirst()
            if count == 1 { for await _ in wait.stream {} }
            return server
        }
    }

    /// Answers after `before` changed something, as time passes while a
    /// confirmation is open.
    private struct Prompter: WritePrompter {
        var answer = WritePromptAnswer.approved(typed: nil)
        var before: @Sendable () async -> Void = {}

        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            await before()
            #expect(prompt.sessionAction == .cancelStatement)
            #expect(prompt.operations.map(\.display) == ["stop 4242"])
            return answer
        }
    }

    private static func operation(
        _ id: Int64 = 4242, query: String = "{ find: 'orders' }", state: SessionActivityState = .active, isIndexBuild: Bool = false,
        role: OwnSessionRole? = nil
    ) -> SessionSnapshot {
        SessionSnapshot(
            key: ServerSessionKey(id: ServerSessionID(id), start: "31"), user: "shop_app", database: "shop", state: state, rawState: "query",
            query: query, ownRole: role, operation: OperationDetail(collection: "orders", isIndexBuild: isIndexBuild)
        )
    }

    private static func monitor(
        _ servers: [Server], listBound: Duration = .seconds(600), firstWaits: Bool = false
    ) -> (ServerOperationMonitor, Openings) {
        let openings = Openings(servers, firstWaits: firstWaits)
        let monitor = ServerOperationMonitor(
            sessionID: UUID(), profileID: nil, ownSessions: OwnServerSessions(), listBound: listBound
        ) { try await openings.next() }
        return (monitor, openings)
    }

    private static func stop(
        _ target: SessionSnapshot, on monitor: ServerOperationMonitor, listedIn listing: ServerActivityListing,
        presenter: (any WritePrompter)? = Prompter(), policy: @Sendable () -> ProtectionPolicy = { ProtectionPolicy(isProduction: false, softDeletionConfirms: true) }
    ) async throws -> SessionActionOutcome {
        let place = WriteTarget(sessionID: UUID(), connectionName: "Shop", databaseName: nil, driver: nil)
        return try await monitor.stop(target, listedIn: listing, at: place, policy: policy, presenter: presenter)
    }

    @Test func theOperationOnScreenIsStoppedOnce() async throws {
        let server = Server([Self.operation(1), Self.operation()])
        let (monitor, openings) = Self.monitor([server])
        let listing = try await monitor.listing()
        #expect(try await Self.stop(Self.operation(), on: monitor, listedIn: listing) == .sent)
        #expect(await server.stopped == [ServerSessionID(4242)])
        #expect(await openings.count == 1)
    }

    @Test func nothingIsSentWithoutAYes() async throws {
        let server = Server([Self.operation()])
        let (monitor, _) = Self.monitor([server])
        let listing = try await monitor.listing()
        #expect(try await Self.stop(Self.operation(), on: monitor, listedIn: listing, presenter: Prompter(answer: .declined)) == .declined)
        #expect(try await Self.stop(Self.operation(), on: monitor, listedIn: listing, presenter: nil) == .declined)
        #expect(await server.stopped.isEmpty)
    }

    /// The mode is on from the start, or is turned on while the question is
    /// open.
    @Test(arguments: [false, true])
    func nothingIsStoppedInReadOnlyMode(isTurnedOnLater: Bool) async throws {
        let server = Server([Self.operation()])
        let (monitor, _) = Self.monitor([server])
        let listing = try await monitor.listing()
        let isReadOnly = OSAllocatedUnfairLock(initialState: !isTurnedOnLater)
        let outcome = try await Self.stop(
            Self.operation(), on: monitor, listedIn: listing, presenter: Prompter { isReadOnly.withLock { $0 = true } },
            policy: { ProtectionPolicy(ConnectionProtection(isReadOnly: isReadOnly.withLock { $0 }), softDeletionConfirms: true) }
        )
        #expect(outcome == .declined)
        #expect(await server.stopped.isEmpty)
    }

    /// While the question is open the operation ends, and the server may
    /// give its number away or tell it to stop.
    @Test(arguments: [
        [], [ServerOperationMonitorTests.operation(query: "{ find: 'customers' }")], [ServerOperationMonitorTests.operation(state: .ending)],
    ])
    func anotherOperationIsNotStopped(now: [SessionSnapshot]) async throws {
        let server = Server([Self.operation()])
        let (monitor, _) = Self.monitor([server])
        let listing = try await monitor.listing()
        await #expect(throws: SessionActionError.sessionChanged) {
            try await Self.stop(Self.operation(), on: monitor, listedIn: listing, presenter: Prompter { await server.now(now) })
        }
        #expect(await server.stopped.isEmpty)
    }

    @Test func whatIsNoClientsIsRefusedBeforeTheQuestion() async throws {
        let refused: [(SessionSnapshot, SessionActionError)] = [
            (Self.operation(isIndexBuild: true), .indexBuild), (Self.operation(state: .background), .serverProcess),
            (Self.operation(role: .main), .ownSession),
        ]
        let server = Server(refused.map(\.0))
        let (monitor, _) = Self.monitor([server])
        let listing = try await monitor.listing()
        for (target, error) in refused {
            await #expect(throws: error) { try await Self.stop(target, on: monitor, listedIn: listing) }
        }
        #expect(await server.stopped.isEmpty)
    }

    /// A list read through a connection that is gone may name operations
    /// that are others now.
    @Test func aLostConnectionIsOpenedAgainAndItsListIsOver() async throws {
        let first = Server([Self.operation()]), second = Server([Self.operation()])
        let (monitor, openings) = Self.monitor([first, second])
        let listing = try await monitor.listing()
        await first.die()
        await #expect(throws: DriverError.self) { try await monitor.listing() }
        #expect(await first.isClosed)
        await #expect(throws: SessionActionError.sessionChanged) {
            try await Self.stop(Self.operation(), on: monitor, listedIn: listing)
        }
        #expect(await openings.count == 2)
        #expect(await second.stopped.isEmpty)
    }

    /// A connection can break without either end being told. The list is
    /// given up then, and the next one takes another connection.
    @Test func aServerThatNeverAnswersIsNotWaitedForForever() async throws {
        let silent = Server([], isSilent: true), next = Server([Self.operation()])
        let (monitor, openings) = Self.monitor([silent, next], listBound: .milliseconds(50))
        let error = await #expect(throws: DriverError.self) { try await monitor.listing() }
        guard case .connectionLost? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        // The next server answers at once, but on a busy machine not always
        // within that time.
        _ = try? await monitor.listing()
        #expect(await openings.count == 2)
    }

    /// A proxy can accept a connection and never answer on it.
    @Test func aConnectionThatDoesNotOpenIsGivenUpAndClosedWhenItComes() async throws {
        let late = Server([]), next = Server([Self.operation()])
        let (monitor, openings) = Self.monitor([late, next], listBound: .milliseconds(50), firstWaits: true)
        let error = await #expect(throws: DriverError.self) { try await monitor.listing() }
        guard case .connectionLost? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        // On a busy machine the next one may not answer within that time.
        _ = try? await monitor.listing()
        #expect(await openings.count == 2)

        openings.wait.continuation.finish()
        for _ in 0..<15_000 {
            if await late.isClosed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await late.isClosed)
        #expect(await late.reads == 0)
    }

    /// Only the server's refusal says that the request had no effect.
    @Test func aRefusalIsToldAndALostAnswerIsNoRefusal() async throws {
        let server = Server([Self.operation()])
        let (monitor, _) = Self.monitor([server])
        let listing = try await monitor.listing()
        await server.failStops(with: .queryFailed(message: "killOp: not authorized", code: 13))
        do {
            _ = try await Self.stop(Self.operation(), on: monitor, listedIn: listing)
            Issue.record("the refusal was not told")
        } catch let error as DriverError {
            #expect(error.detail == "killOp: not authorized")
        }
        await server.failStops(with: .connectionLost("gone"))
        await #expect(throws: SessionActionError.outcomeUnknown) {
            try await Self.stop(Self.operation(), on: monitor, listedIn: listing)
        }
    }

    @Test func aStricterPolicyDuringTheQuestionStopsIt() async throws {
        let server = Server([Self.operation()])
        let (monitor, _) = Self.monitor([server])
        let listing = try await monitor.listing()
        let asked = Asked()
        let outcome = try await Self.stop(Self.operation(), on: monitor, listedIn: listing) {
            asked.again()
            return ProtectionPolicy(isProduction: asked.count > 1, softDeletionConfirms: true)
        }
        #expect(outcome == .declined)
        #expect(await server.stopped.isEmpty)
    }

    @Test func closingEndsTheConnectionForGood() async throws {
        let server = Server([])
        let (monitor, openings) = Self.monitor([server])
        _ = try await monitor.listing()
        await monitor.close()
        #expect(await server.isClosed)
        await #expect(throws: DriverError.self) { try await monitor.listing() }
        #expect(await openings.count == 1)
    }

    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var times = 0
        var count: Int { lock.withLock { times } }
        func again() { lock.withLock { times += 1 } }
    }
}
