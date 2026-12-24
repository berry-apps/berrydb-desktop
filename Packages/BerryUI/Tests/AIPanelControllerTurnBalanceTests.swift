import BerryAI
import BerryLicense
import BerryStore
import Foundation
import Testing

@testable import BerryUI

/// The panel's balance after a completed turn: the turn's own price at once,
/// then the server's figures, once per turn and only when they include it.
@MainActor
@Suite("AI panel balance after a turn", .timeLimit(.minutes(2)))
struct AIPanelControllerTurnBalanceTests {
    private typealias Balance = AIPanelController.Balance

    @Test func balanceRefreshesOnStreamEOFAfterComplete() async throws {
        let setup = try Setup(balances: [Self.credit(5_000_000), Self.credit(4_990_000)], price: nil)
        await setup.controller.refreshBalance(force: true)

        await setup.session.send("go")
        #expect(setup.server.fetches == 1, "the server has not booked the turn yet")

        setup.transport.close()
        try #require(await eventually { setup.controller.balance == Self.credit(4_990_000) })
        #expect(setup.server.fetches == 2)
        #expect(setup.booking.waits == 0, "a server without a price books before it closes the stream")
    }

    /// The deployed server sends the price, closes the stream, and books the
    /// turn after that.
    @Test func thePriceShowsAtOnceAndTheServersFiguresAfterTheBooking() async throws {
        let setup = try Setup(balances: [Self.credit(5_000_000), Self.credit(4_900_000)], price: 250_000)
        await setup.controller.refreshBalance(force: true)

        await setup.session.send("go")
        #expect(setup.controller.balance?.balanceMicros == 4_750_000)
        #expect(setup.controller.balance?.wallets.map(\.used) == [5_250_000])

        setup.transport.close()
        try #require(await eventually { setup.booking.waits == 1 })
        #expect(setup.server.fetches == 1)
        setup.booking.finish()
        try #require(await eventually { setup.controller.balance == Self.credit(4_900_000) })
        #expect(setup.server.fetches == 2)
    }

    /// With the panel closed nothing reads the stream to its end, and the
    /// balance still catches up.
    @Test func aClosedPanelStillRefreshesTheBalance() async throws {
        let setup = try Setup(balances: [Self.credit(4_000_000)], price: nil)
        await setup.session.send("go")

        setup.session.stopReadingCompletedStream()

        try #require(await eventually { setup.booking.waits == 1 })
        setup.booking.finish()
        try #require(await eventually { setup.controller.balance == Self.credit(4_000_000) })
    }

    @Test func theNextCompletedTurnReplacesAWaitingRefresh() async throws {
        let setup = try Setup(balances: [Self.credit(3_000_000)], price: 1_000)
        await setup.session.send("first")
        setup.transport.close()
        try #require(await eventually { setup.booking.waits == 1 })

        await setup.session.send("second")
        setup.transport.close()
        try #require(await eventually { setup.booking.waits == 2 })
        setup.booking.finish()

        try #require(await eventually { setup.controller.balance == Self.credit(3_000_000) })
        #expect(setup.server.fetches == 1)
    }

    /// Which wallet pays is the server's decision while a trial or an
    /// admin's budget is active, and an unconfirmed device shows no credit.
    @Test func thePriceIsTakenOnlyOffCreditThatCertainlyPaid() {
        var trial = Self.credit(5_000_000, quotaFallbackActive: true)
        trial.charge(sellMicros: 1_000)
        #expect(trial == Self.credit(5_000_000, quotaFallbackActive: true))

        var withTrial = Self.credit(5_000_000)
        withTrial.wallets.insert(Balance.Wallet(
            kind: .trial, unit: .tokens, limit: 1_000, used: 10, level: .ok, expiresAt: nil, models: [], untracked: 0
        ), at: 0)
        let trialPays = withTrial
        withTrial.charge(sellMicros: 1_000)
        #expect(withTrial == trialPays)

        var unconfirmed = Self.credit(5_000_000)
        unconfirmed.verified = false
        let before = unconfirmed
        unconfirmed.charge(sellMicros: 1_000)
        #expect(unconfirmed == before)

        var nearlyEmpty = Self.credit(500)
        nearlyEmpty.charge(sellMicros: 1_000)
        #expect(nearlyEmpty.balanceMicros == 0)
        #expect(nearlyEmpty.isExhausted)
    }

    // MARK: - Helpers

    private static func credit(_ micros: Int, quotaFallbackActive: Bool = false) -> Balance {
        var balance = Balance(
            plan: "topup", tokenQuota: .init(used: 0, limit: 0), balanceMicros: micros, totalTokensUsed: nil,
            lowBalance: false, totalBudgetUsedPercent: nil, models: [], quotaFallbackActive: quotaFallbackActive
        )
        balance.wallets = [Balance.Wallet(
            kind: .paid, unit: .microUSD, limit: 10_000_000, used: 10_000_000 - micros, level: .ok, expiresAt: nil,
            models: [], untracked: 0
        )]
        return balance
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(150)
        while !condition() {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return true
    }

    @MainActor
    private struct Setup {
        let controller: AIPanelController
        let session: AISession
        let transport: CompletingTransport
        let server: BalanceServer
        let booking = Booking()

        init(balances: [Balance], price: Int?) throws {
            let store = try BerryStore(path: ":memory:")
            controller = AIPanelController(
                license: LicenseManager(client: LicenseClient(baseURL: URL(string: "https://example.invalid")!)),
                backendURL: URL(string: "https://example.invalid")!, store: store
            )
            transport = CompletingTransport(price: price)
            server = BalanceServer(balances)
            session = AISession(
                transport: transport, executor: NoTools(), dialect: "postgres", schemaDigest: "d", store: store
            )
            controller.apiToken = { "test-token" }
            controller.fetchBalance = { [server] _, _ in server.next() }
            controller.turnBooked = { [booking] in await booking.wait() }
            controller.refreshBalance(afterTurnsOf: session)
        }
    }

    /// Answers with each balance in turn, then with the last one again.
    private final class BalanceServer: @unchecked Sendable {
        private let lock = NSLock()
        private let balances: [Balance]
        private var count = 0
        init(_ balances: [Balance]) { self.balances = balances }
        var fetches: Int { lock.withLock { count } }
        func next() -> Balance {
            lock.withLock {
                count += 1
                return balances[min(count, balances.count) - 1]
            }
        }
    }

    /// Holds every wait for the server's booking until `finish`.
    private final class Booking: @unchecked Sendable {
        private let lock = NSLock()
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var count = 0
        var waits: Int { lock.withLock { count } }
        func wait() async {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    count += 1
                    waiters.append(continuation)
                }
            }
        }
        func finish() {
            let released = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                defer { waiters = [] }
                return waiters
            }
            for waiter in released { waiter.resume() }
        }
    }

    private struct NoTools: AIToolExecutor {
        func execute(_ call: AIToolCall) async -> ToolOutcome { .ok("{}") }
    }

    /// Completes every turn at once and leaves its stream open.
    private final class CompletingTransport: AITransport, @unchecked Sendable {
        private let lock = NSLock()
        private let price: Int?
        private var stream: AsyncThrowingStream<AIStreamEvent, Error>.Continuation?
        init(price: Int?) { self.price = price }

        func close() { lock.withLock { stream }?.finish() }

        func postMessage(threadID: String, text: String, tools: [AIToolSpec]) -> AsyncThrowingStream<AIStreamEvent, Error> {
            AsyncThrowingStream { continuation in
                lock.withLock { stream = continuation }
                continuation.yield(AIStreamEvent(threadID: threadID, event: .delta("Done.")))
                continuation.yield(AIStreamEvent(threadID: threadID, event: .complete(totalTokens: 1, sellMicros: price)))
            }
        }

        func createThread(dialect: String, schemaDigest: String) async throws -> String { "unused" }
        func postToolResult(
            threadID: String, callID: String, dispatchNonce: String, capabilitySetDigest: String, status: String,
            resultJSON: String?
        ) async throws {}
        func rankSkills(skills: [SkillRankInput], query: String) async -> [String] { [] }
    }
}
