import Combine
import Foundation

/// An AI credit pack as the App Store sells it. `displayPrice` is Apple's
/// localized price for the buyer's storefront, so no price is hard-coded.
public struct StoreProduct: Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let displayPrice: String
    public let price: Decimal

    public init(id: String, displayName: String, displayPrice: String, price: Decimal) {
        self.id = id
        self.displayName = displayName
        self.displayPrice = displayPrice
        self.price = price
    }
}

/// A verified StoreKit transaction. `jws` is the signed form the server
/// verifies; `finish` tells StoreKit the purchase is settled.
public struct StoreTransaction: Sendable {
    public let id: UInt64
    public let jws: String
    public let finish: @Sendable () async -> Void

    public init(id: UInt64, jws: String, finish: @escaping @Sendable () async -> Void) {
        self.id = id
        self.jws = jws
        self.finish = finish
    }
}

/// A purchase StoreKit completed without a result this app can redeem.
public enum StorePurchaseError: Error, Equatable, Sendable {
    /// StoreKit could not verify the signed transaction.
    case unverified
    /// A purchase result added to StoreKit after this code was written.
    case unknownResult
}

public enum StorePurchaseResult: Sendable {
    case purchased(StoreTransaction)
    /// Waiting for Ask to Buy or Strong Customer Authentication; the
    /// approved transaction arrives later through `updates()`.
    case pending
    case cancelled
}

/// The part of StoreKit the purchase controller uses, so the controller is
/// tested without the App Store. Only verified transactions pass through.
public protocol StoreKitPort: Sendable {
    func products(ids: [String]) async throws -> [StoreProduct]
    func purchase(_ id: String, accountToken: UUID) async throws -> StorePurchaseResult
    func updates() -> AsyncStream<StoreTransaction>
    func unfinished() async -> [StoreTransaction]
}

/// Buys AI credit packs with StoreKit and redeems each transaction with the
/// server. A transaction is finished only once the server's answer settles
/// it (`AppStoreRedeemOutcome.finishesTransaction`); every other answer
/// leaves it in `Transaction.unfinished`, where `redeemUnfinished()` and the
/// update listener pick it up again.
@MainActor
public final class AppStorePurchases: ObservableObject {
    public enum State: Equatable, Sendable {
        case idle
        case loading
        case purchasing(String)
        case pending
        case credited(capped: Bool)
        case problem(AppStoreRedeemIssue)
    }

    /// The consumable packs, in the order of their price tiers.
    public static let productIDs = [
        "dev.berrydb.app.credit.499",
        "dev.berrydb.app.credit.999",
        "dev.berrydb.app.credit.1999",
        "dev.berrydb.app.credit.4999",
        "dev.berrydb.app.credit.9999",
    ]

    @Published public private(set) var products: [StoreProduct] = []
    @Published public private(set) var state: State = .idle
    /// Whether a product request has finished, so an empty `products` can
    /// be told apart from one not asked for yet.
    @Published public private(set) var productsLoaded = false
    /// Counts credits whose license refresh has finished. It moves on every
    /// credit, also while `state` already reads `.credited`, so a view that
    /// watches it reloads the refreshed license once per credit.
    @Published public private(set) var creditCount = 0

    private let store: any StoreKitPort
    private let client: LicenseClient
    private let token: @Sendable () -> String?
    private let resync: @MainActor () async -> Void
    /// One redeem per transaction id at a time: the same transaction can
    /// arrive from `purchase()` and from `Transaction.updates`, or from two
    /// launch-time sweeps, and a second post would only race the first.
    private var inFlight: [UInt64: Task<AppStoreRedeemOutcome, Never>] = [:]
    private var listener: Task<Void, Never>?
    /// Kept transactions whose problem has been shown. A kept transaction is
    /// posted again on every sweep, and repeating its refusal each time
    /// would bury anything newer.
    private var shownProblems: Set<UInt64> = []

    /// - Parameters:
    ///   - token: the stored device token, nil when signed out. Never the
    ///     development fallback token, which belongs to no account.
    ///   - resync: refreshes the license after a credit, so an expired
    ///     trial that the server moved to the "topup" plan unlocks AI.
    public init(
        store: any StoreKitPort,
        client: LicenseClient,
        token: @escaping @Sendable () -> String? = { LicenseManager.storedToken() },
        resync: @escaping @MainActor () async -> Void
    ) {
        self.store = store
        self.client = client
        self.token = token
        self.resync = resync
    }

    /// Refreshes `license` with the stored bearer token after a credit. The
    /// server moves that token to the "topup" plan in place, and the device
    /// lookup (`LicenseManager.syncFromBackend()`) only finds accounts that
    /// hold a license key, so it would miss the new plan.
    public convenience init(
        store: any StoreKitPort,
        client: LicenseClient,
        license: LicenseManager,
        token: @escaping @Sendable () -> String? = { LicenseManager.storedToken() }
    ) {
        self.init(store: store, client: client, token: token, resync: { [license] in
            guard let token = token() else { return }
            await license.refresh(token: token)
        })
    }

    public var isPurchasing: Bool {
        if case .purchasing = state { return true }
        return false
    }

    public func loadProducts() async {
        if state == .idle { state = .loading }
        // A failed request is not a purchase problem: nothing was bought,
        // and the section says the packs are unavailable.
        if let loaded = try? await store.products(ids: Self.productIDs) {
            let known = Set(Self.productIDs)
            products = loaded.filter { known.contains($0.id) }.sorted { $0.price < $1.price }
        }
        productsLoaded = true
        if state == .loading { state = .idle }
    }

    public func buy(_ productID: String) async {
        guard !isPurchasing else { return }
        // Checked before StoreKit runs: a purchase needs the account token
        // the server issues to a signed-in account, and charging first
        // would leave a purchase no account can claim.
        guard let token = token() else {
            state = .problem(.signInRequired)
            return
        }
        state = .purchasing(productID)
        let accountToken: UUID
        do {
            accountToken = try await client.appStoreAccountToken(token: token)
        } catch {
            state = Self.state(for: .from(.failure(error)))
            return
        }
        let result: StorePurchaseResult
        do {
            result = try await store.purchase(productID, accountToken: accountToken)
        } catch StorePurchaseError.unverified {
            state = .problem(.unverified)
            return
        } catch {
            state = .problem(.temporary)
            return
        }
        switch result {
        case .purchased(let transaction):
            let outcome = await redeem(transaction)
            if case .keep = outcome { shownProblems.insert(transaction.id) }
            state = Self.state(for: outcome)
        case .pending:
            state = .pending
        case .cancelled:
            state = .idle
        }
    }

    /// Redeems every transaction StoreKit still holds unfinished: purchases
    /// whose redeem failed, was refused for a reason that can clear, or
    /// completed while the app was not running.
    /// https://developer.apple.com/documentation/storekit/transaction/unfinished
    public func redeemUnfinished() async {
        var outcomes: [(id: UInt64, outcome: AppStoreRedeemOutcome)] = []
        for transaction in await store.unfinished() {
            outcomes.append((transaction.id, await redeem(transaction)))
        }
        showInBackground(outcomes)
    }

    /// Redeems transactions StoreKit delivers while the app runs: approved
    /// Ask to Buy purchases, purchases made on another device, and
    /// redeliveries. Apple asks for this listener from launch, or such
    /// transactions are missed. The listener holds the controller weakly:
    /// once the controller is released, it stops at the next delivered
    /// transaction. The app keeps one controller for its whole run.
    /// https://developer.apple.com/documentation/storekit/transaction/updates
    public func startListening() {
        guard listener == nil else { return }
        let updates = store.updates()
        listener = Task.detached { [weak self] in
            for await transaction in updates {
                guard let self else { return }
                let outcome = await self.redeem(transaction)
                await self.showInBackground([(transaction.id, outcome)])
            }
        }
    }

    /// The outcome for one transaction, sharing the redeem already running
    /// for the same id. The task is registered before the first suspension,
    /// so a second caller on the main actor always finds it.
    func redeem(_ transaction: StoreTransaction) async -> AppStoreRedeemOutcome {
        if let running = inFlight[transaction.id] {
            return await running.value
        }
        let task = Task { await self.settle(transaction) }
        inFlight[transaction.id] = task
        let outcome = await task.value
        inFlight[transaction.id] = nil
        return outcome
    }

    private func settle(_ transaction: StoreTransaction) async -> AppStoreRedeemOutcome {
        guard let token = token() else { return .keep(.signInRequired) }
        let outcome: AppStoreRedeemOutcome
        do {
            outcome = .from(.success(try await client.redeemAppStore(signedTransaction: transaction.jws, token: token)))
        } catch {
            outcome = .from(.failure(error))
        }
        if outcome.finishesTransaction {
            await transaction.finish()
        }
        if case .credited = outcome {
            // The credit is settled; the purchase result is shown without
            // waiting for the license refresh.
            Task {
                await self.resync()
                self.creditCount += 1
            }
        }
        return outcome
    }

    /// Outcomes of redeems nobody waits on (launch, sheet open, sign-in,
    /// `Transaction.updates`). A credit wins over a problem in the same
    /// batch, and a kept transaction's problem is shown only once. A
    /// purchase the user started is still running, so its own result
    /// follows instead.
    private func showInBackground(_ outcomes: [(id: UInt64, outcome: AppStoreRedeemOutcome)]) {
        guard !isPurchasing else { return }
        if let credit = outcomes.first(where: {
            if case .credited = $0.outcome { true } else if case .alreadyCredited = $0.outcome { true } else { false }
        }) {
            state = Self.state(for: credit.outcome)
            return
        }
        for (id, outcome) in outcomes {
            if case .keep = outcome {
                guard shownProblems.insert(id).inserted else { continue }
            }
            state = Self.state(for: outcome)
            return
        }
    }

    private static func state(for outcome: AppStoreRedeemOutcome) -> State {
        switch outcome {
        case .credited(let capped): .credited(capped: capped)
        case .alreadyCredited: .credited(capped: false)
        case .keep(let issue), .discard(let issue): .problem(issue)
        }
    }
}
