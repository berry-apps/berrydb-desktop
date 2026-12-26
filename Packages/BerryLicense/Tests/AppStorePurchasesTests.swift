import Foundation
import Testing

@testable import BerryLicense

/// StoreKit stand-in: products, purchase results and transactions are
/// scripted, and every `finish()` is counted.
private final class FakeStore: StoreKitPort, @unchecked Sendable {
    private let lock = NSLock()
    private var _products: [StoreProduct] = []
    private var _productsFail = false
    private var _purchaseResult: StorePurchaseResult = .cancelled
    private var _purchaseError: (any Error)?
    private var _unfinished: [StoreTransaction] = []
    private var _purchases: [(id: String, accountToken: UUID)] = []
    private var _finished: [UInt64] = []
    private let stream: AsyncStream<StoreTransaction>
    private let continuation: AsyncStream<StoreTransaction>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream(of: StoreTransaction.self)
    }

    var purchases: [(id: String, accountToken: UUID)] { lock.withLock { _purchases } }
    var finished: [UInt64] { lock.withLock { _finished } }

    func setProducts(_ products: [StoreProduct]) { lock.withLock { _products = products } }
    func failProducts() { lock.withLock { _productsFail = true } }
    func setPurchaseResult(_ result: StorePurchaseResult) { lock.withLock { _purchaseResult = result } }
    func failPurchase(_ error: any Error) { lock.withLock { _purchaseError = error } }
    func setUnfinished(_ transactions: [StoreTransaction]) { lock.withLock { _unfinished = transactions } }
    func deliver(_ transaction: StoreTransaction) { continuation.yield(transaction) }

    /// A transaction whose `finish()` is recorded here and drops it from
    /// `unfinished`, as StoreKit does.
    func transaction(_ id: UInt64) -> StoreTransaction {
        StoreTransaction(id: id, jws: "jws-\(id)") { [self] in
            lock.withLock {
                _finished.append(id)
                _unfinished.removeAll { $0.id == id }
            }
        }
    }

    func products(ids: [String]) async throws -> [StoreProduct] {
        try lock.withLock {
            if _productsFail { throw URLError(.notConnectedToInternet) }
            return _products
        }
    }

    func purchase(_ id: String, accountToken: UUID) async throws -> StorePurchaseResult {
        try lock.withLock {
            _purchases.append((id, accountToken))
            if let _purchaseError { throw _purchaseError }
            return _purchaseResult
        }
    }

    func updates() -> AsyncStream<StoreTransaction> { stream }

    func unfinished() async -> [StoreTransaction] { lock.withLock { _unfinished } }
}

/// Mutable server answers for the stubbed `LicenseClient`.
private final class FakeServer: @unchecked Sendable {
    private let lock = NSLock()
    private var _redeem: (Int, String) = (200, #"{"status":"credited","balance_micros":4990000}"#)
    private var _redeemDelay: TimeInterval = 0
    private var _queued: [(Int, String)] = []
    let log = AppStoreRequestLog()

    static let accountToken = UUID(uuidString: "6F1C2A52-8D0B-4C1E-9A77-3B5D2E0F4C11")!

    func setRedeem(_ status: Int, _ body: String) { lock.withLock { _redeem = (status, body) } }
    func setRedeemDelay(_ seconds: TimeInterval) { lock.withLock { _redeemDelay = seconds } }
    /// Answers for the next redeems, in order, before the standing answer.
    func queueRedeems(_ answers: [(Int, String)]) { lock.withLock { _queued += answers } }

    var redeems: [AppStoreSeenRequest] { log.requests.filter { $0.path == "/v1/ai/topup/appstore" } }

    func client() -> LicenseClient {
        appStoreStubbedClient(log) { [self] path in
            if path == "/v1/ai/appstore/account-token" {
                return (200, #"{"token":"\#(Self.accountToken.uuidString.lowercased())"}"#)
            }
            let (answer, delay) = lock.withLock {
                (_queued.isEmpty ? _redeem : _queued.removeFirst(), _redeemDelay)
            }
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            return answer
        }
    }
}

/// The device token as the controller reads it; nil means signed out.
private final class TokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: String?
    init(_ value: String?) { _value = value }
    var value: String? {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

/// Holds a resync open until the test releases it.
@MainActor
private final class Gate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

@MainActor
private final class Counter {
    var value = 0
}

private let downAnswer = (503, #"{"code":"retry","message":"try again"}"#)

@MainActor
@Suite("App Store purchases: controller and listener")
struct AppStorePurchasesTests {
    private let store = FakeStore()
    private let server = FakeServer()
    private let token = TokenBox("device-token")

    private func makeController(onResync: @escaping @MainActor () -> Void = {}) -> AppStorePurchases {
        AppStorePurchases(
            store: store,
            client: server.client(),
            token: { [token] in token.value },
            resync: { onResync() }
        )
    }

    /// Waits for work started off the test's own call stack, such as the
    /// update listener.
    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        // Up to 150 seconds: shared CI runners can be slow to schedule the
        // listener task.
        for _ in 0..<15_000 where !condition() {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    @Test func buySendsTheServerAccountTokenAndFinishesOnCredit() async throws {
        store.setPurchaseResult(.purchased(store.transaction(42)))
        let purchases = makeController()

        await purchases.buy("dev.berrydb.app.credit.499")

        let purchase = try #require(store.purchases.first)
        #expect(purchase.id == "dev.berrydb.app.credit.499")
        #expect(purchase.accountToken == FakeServer.accountToken)
        let redeem = try #require(server.redeems.first)
        #expect(redeem.body == ["signed_transaction": "jws-42"])
        #expect(redeem.authorization == "Bearer device-token")
        #expect(store.finished == [42])
        #expect(purchases.state == .credited(capped: false))
    }

    @Test func buyKeepsTheTransactionWhenTheServerIsDown() async {
        let transaction = store.transaction(9)
        store.setPurchaseResult(.purchased(transaction))
        store.setUnfinished([transaction])
        server.setRedeem(downAnswer.0, downAnswer.1)
        let purchases = makeController()

        await purchases.buy("dev.berrydb.app.credit.999")

        #expect(store.finished.isEmpty)
        #expect(purchases.state == .problem(.temporary))

        server.setRedeem(200, #"{"status":"credited","balance_micros":9990000}"#)
        await purchases.redeemUnfinished()

        #expect(server.redeems.count == 2)
        #expect(store.finished == [9])
        #expect(purchases.state == .credited(capped: false))
    }

    @Test func aMacWithoutNetworkKeepsTheTransaction() async {
        store.setPurchaseResult(.purchased(store.transaction(10)))
        server.setRedeem(0, "")
        let purchases = makeController()

        await purchases.buy("dev.berrydb.app.credit.999")

        #expect(store.finished.isEmpty)
        #expect(purchases.state == .problem(.temporary))
    }

    @Test func signedOutPurchaseIsKeptAndRedeemedAfterSignIn() async {
        token.value = nil
        store.setUnfinished([store.transaction(5)])
        let purchases = makeController()

        await purchases.buy("dev.berrydb.app.credit.499")

        #expect(store.purchases.isEmpty)
        #expect(purchases.state == .problem(.signInRequired))

        await purchases.redeemUnfinished()

        #expect(server.redeems.isEmpty)
        #expect(store.finished.isEmpty)

        token.value = "device-token"
        await purchases.redeemUnfinished()

        #expect(server.redeems.count == 1)
        #expect(store.finished == [5])
    }

    @Test func aSignedOutAnswerFromTheServerKeepsTheTransaction() async {
        store.setPurchaseResult(.purchased(store.transaction(6)))
        server.setRedeem(401, #"{"code":"plan_required","message":"Missing or unknown token"}"#)
        let purchases = makeController()

        await purchases.buy("dev.berrydb.app.credit.499")

        #expect(store.finished.isEmpty)
        #expect(purchases.state == .problem(.signInRequired))
    }

    @Test func sameTransactionFromPurchaseAndUpdatesIsRedeemedOnce() async {
        server.setRedeemDelay(0.2)
        let purchases = makeController()
        let transaction = store.transaction(7)

        async let first = purchases.redeem(transaction)
        async let second = purchases.redeem(transaction)
        let outcomes = await [first, second]

        #expect(server.redeems.count == 1)
        #expect(outcomes == [.credited(capped: false), .credited(capped: false)])
        #expect(store.finished == [7])
    }

    @Test func pendingPurchaseShowsWaitingAndIsRedeemedFromUpdates() async {
        store.setPurchaseResult(.pending)
        let purchases = makeController()
        purchases.startListening()

        await purchases.buy("dev.berrydb.app.credit.1999")

        #expect(purchases.state == .pending)
        #expect(server.redeems.isEmpty)

        store.deliver(store.transaction(11))
        // The transaction is finished before the outcome is shown, with a
        // suspension in between, so wait for the state itself.
        await waitUntil { purchases.state == .credited(capped: false) }

        #expect(server.redeems.count == 1)
        #expect(store.finished == [11])
        #expect(purchases.state == .credited(capped: false))
    }

    @Test func cancelledPurchaseLeavesNoProblem() async {
        store.setPurchaseResult(.cancelled)
        let purchases = makeController()

        await purchases.buy("dev.berrydb.app.credit.499")

        #expect(purchases.state == .idle)
        #expect(server.redeems.isEmpty)
    }

    @Test func productsAreSortedByPriceAndUnknownIdsIgnored() async {
        store.setProducts([
            StoreProduct(id: "dev.berrydb.app.credit.1999", displayName: "AI Credit", displayPrice: "$19.99", price: 19.99),
            StoreProduct(id: "dev.berrydb.app.other", displayName: "Other", displayPrice: "$0.99", price: 0.99),
            StoreProduct(id: "dev.berrydb.app.credit.499", displayName: "AI Credit", displayPrice: "$4.99", price: 4.99),
        ])
        let purchases = makeController()

        await purchases.loadProducts()

        #expect(purchases.products.map(\.id) == ["dev.berrydb.app.credit.499", "dev.berrydb.app.credit.1999"])
        #expect(purchases.productsLoaded)
        #expect(purchases.state == .idle)
    }

    @Test func aFailedProductRequestIsNotAPurchaseProblem() async {
        store.failProducts()
        let purchases = makeController()

        await purchases.loadProducts()

        #expect(purchases.products.isEmpty)
        #expect(purchases.productsLoaded)
        #expect(purchases.state == .idle)
    }

    @Test func productIDsAreTheFivePacks() {
        #expect(AppStorePurchases.productIDs == [
            "dev.berrydb.app.credit.499", "dev.berrydb.app.credit.999", "dev.berrydb.app.credit.1999",
            "dev.berrydb.app.credit.4999", "dev.berrydb.app.credit.9999",
        ])
    }

    @Test func creditTriggersALicenseResync() async {
        store.setPurchaseResult(.purchased(store.transaction(12)))
        let resyncs = Counter()
        let purchases = makeController { resyncs.value += 1 }

        await purchases.buy("dev.berrydb.app.credit.499")
        await waitUntil { purchases.creditCount == 1 }

        #expect(purchases.state == .credited(capped: false))
        #expect(resyncs.value == 1)
        #expect(purchases.creditCount == 1)
    }

    /// The purchase result is shown before the license refresh finishes, and
    /// `creditCount` moves only once the refreshed license is stored.
    @Test func theCreditIsShownBeforeTheResyncFinishes() async {
        store.setPurchaseResult(.purchased(store.transaction(16)))
        let gate = Gate()
        let purchases = AppStorePurchases(
            store: store, client: server.client(), token: { [token] in token.value },
            resync: { await gate.wait() }
        )

        await purchases.buy("dev.berrydb.app.credit.499")

        #expect(purchases.state == .credited(capped: false))
        #expect(purchases.creditCount == 0)

        gate.open()
        await waitUntil { purchases.creditCount == 1 }
        #expect(purchases.creditCount == 1)
    }

    /// A second credit while the state already reads credited still moves
    /// `creditCount`, so views watching it refresh again.
    @Test func aBackgroundCreditWhileCreditedIsStillSeen() async {
        store.setPurchaseResult(.purchased(store.transaction(17)))
        let purchases = makeController()
        purchases.startListening()

        await purchases.buy("dev.berrydb.app.credit.499")
        await waitUntil { purchases.creditCount == 1 }
        store.deliver(store.transaction(18))
        await waitUntil { purchases.creditCount == 2 }

        #expect(purchases.state == .credited(capped: false))
        #expect(purchases.creditCount == 2)
    }

    /// A sweep that credits one purchase and is refused for another shows
    /// the credit.
    @Test func aSweepShowsACreditOverAProblem() async {
        store.setUnfinished([store.transaction(20), store.transaction(21)])
        server.queueRedeems([
            (200, #"{"status":"credited","balance_micros":4990000}"#),
            (409, #"{"code":"held","message":"The purchase is held for review"}"#),
        ])
        let purchases = makeController()

        await purchases.redeemUnfinished()

        #expect(server.redeems.count == 2)
        #expect(purchases.state == .credited(capped: false))
        #expect(store.finished == [20])
    }

    /// A kept purchase is posted on every sweep, but its problem is shown
    /// only the first time.
    @Test func aKeptPurchaseShowsItsProblemOnce() async {
        store.setUnfinished([store.transaction(22)])
        server.setRedeem(409, #"{"code":"held","message":"The purchase is held for review"}"#)
        let purchases = makeController()

        await purchases.redeemUnfinished()
        #expect(purchases.state == .problem(.held))

        store.setPurchaseResult(.cancelled)
        await purchases.buy("dev.berrydb.app.credit.499")
        #expect(purchases.state == .idle)

        await purchases.redeemUnfinished()
        #expect(server.redeems.count == 2)
        #expect(purchases.state == .idle)
    }

    /// An explicit purchase always shows its own outcome, even for a
    /// transaction whose problem a sweep already showed.
    @Test func aPurchaseShowsItsOwnOutcomeEvenWhenShownBefore() async {
        let transaction = store.transaction(23)
        store.setUnfinished([transaction])
        server.setRedeem(409, #"{"code":"held","message":"The purchase is held for review"}"#)
        let purchases = makeController()
        await purchases.redeemUnfinished()
        store.setPurchaseResult(.cancelled)
        await purchases.buy("dev.berrydb.app.credit.499")
        #expect(purchases.state == .idle)

        store.setPurchaseResult(.purchased(transaction))
        await purchases.buy("dev.berrydb.app.credit.499")

        #expect(purchases.state == .problem(.held))
    }

    @Test func anUnverifiedPurchaseIsNamedAndNotPosted() async {
        store.failPurchase(StorePurchaseError.unverified)
        let purchases = makeController()

        await purchases.buy("dev.berrydb.app.credit.499")

        #expect(purchases.state == .problem(.unverified))
        #expect(server.redeems.isEmpty)
    }

    @Test func anUnknownPurchaseResultIsAProblemNotACancel() async {
        store.failPurchase(StorePurchaseError.unknownResult)
        let purchases = makeController()

        await purchases.buy("dev.berrydb.app.credit.499")

        #expect(purchases.state == .problem(.temporary))
    }

    /// A refund can be reversed, and the reversal is credited on a later
    /// delivery, so a refunded purchase stays unfinished.
    @Test func aRefundedPurchaseIsKeptAndNamed() async {
        store.setPurchaseResult(.purchased(store.transaction(13)))
        server.setRedeem(409, #"{"code":"refunded","message":"The purchase was refunded"}"#)
        let resyncs = Counter()
        let purchases = makeController { resyncs.value += 1 }

        await purchases.buy("dev.berrydb.app.credit.499")

        #expect(store.finished.isEmpty)
        #expect(purchases.state == .problem(.refunded))
        #expect(resyncs.value == 0)
    }

    @Test func aRevokedPurchaseIsFinished() async {
        store.setPurchaseResult(.purchased(store.transaction(14)))
        server.setRedeem(400, #"{"code":"transaction_revoked","message":"The App Store purchase was refunded"}"#)
        let purchases = makeController()

        await purchases.buy("dev.berrydb.app.credit.499")

        #expect(store.finished == [14])
        #expect(purchases.state == .problem(.refunded))
    }

    /// The server moves the device's token to the "topup" plan in place, so
    /// the license is refreshed with that bearer token; the device lookup
    /// would not find an account without a license key.
    @Test func aCreditRefreshesTheLicenseWithTheBearerToken() async {
        store.setPurchaseResult(.purchased(store.transaction(15)))
        let license = LicenseManager(client: server.client())
        license.persistInstalled = { _, _ in }
        license.clearOnRejection = {}
        let purchases = AppStorePurchases(
            store: store, client: server.client(), license: license, token: { [token] in token.value }
        )

        await purchases.buy("dev.berrydb.app.credit.499")
        await waitUntil { purchases.creditCount == 1 }

        #expect(purchases.state == .credited(capped: false))
        let refreshes = server.log.requests.filter { $0.path == "/v1/licenses/refresh" }
        #expect(refreshes.count == 1)
        #expect(refreshes.first?.authorization == "Bearer device-token")
        #expect(!server.log.requests.contains { $0.path == "/v1/licenses/by-device" })
    }
}
