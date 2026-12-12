import Foundation
import os
import StoreKit

/// `StoreKitPort` over StoreKit 2.
///
/// Transactions whose `VerificationResult` is `.unverified` are dropped and
/// logged, never handed on. The server verifies every signed transaction
/// again with Apple's certificate chain; this check only keeps a transaction
/// StoreKit itself could not verify from being posted.
/// https://developer.apple.com/documentation/storekit/verificationresult
public struct LiveStoreKit: StoreKitPort {
    private static let log = Logger(subsystem: "dev.berrydb", category: "storekit")

    public enum Failure: Error, Equatable {
        case unknownProduct
    }

    public init() {}

    public func products(ids: [String]) async throws -> [StoreProduct] {
        try await Product.products(for: ids).map {
            StoreProduct(id: $0.id, displayName: $0.displayName, displayPrice: $0.displayPrice, price: $0.price)
        }
    }

    /// `appAccountToken` ties the purchase to the BerryDB account that asked
    /// for it; Apple returns it inside the signed transaction, where the
    /// server checks it.
    /// https://developer.apple.com/documentation/storekit/product/purchaseoption/appaccounttoken(_:)
    public func purchase(_ id: String, accountToken: UUID) async throws -> StorePurchaseResult {
        guard let product = try await Product.products(for: [id]).first else { throw Failure.unknownProduct }
        switch try await product.purchase(options: [.appAccountToken(accountToken)]) {
        case .success(let verification):
            guard let transaction = Self.verified(verification) else { throw StorePurchaseError.unverified }
            return .purchased(transaction)
        case .pending:
            return .pending
        case .userCancelled:
            return .cancelled
        // Reported as a problem rather than a cancel, so a purchase that
        // went through under a new result type is not shown as abandoned.
        @unknown default:
            throw StorePurchaseError.unknownResult
        }
    }

    public func updates() -> AsyncStream<StoreTransaction> {
        AsyncStream { continuation in
            let task = Task {
                for await verification in Transaction.updates {
                    if let transaction = Self.verified(verification) {
                        continuation.yield(transaction)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func unfinished() async -> [StoreTransaction] {
        var transactions: [StoreTransaction] = []
        for await verification in Transaction.unfinished {
            if let transaction = Self.verified(verification) {
                transactions.append(transaction)
            }
        }
        return transactions
    }

    private static func verified(_ verification: VerificationResult<Transaction>) -> StoreTransaction? {
        switch verification {
        case .verified(let transaction):
            return StoreTransaction(id: transaction.id, jws: verification.jwsRepresentation) {
                await transaction.finish()
            }
        case .unverified(let transaction, let error):
            log.error("unverified App Store transaction \(transaction.id, privacy: .public) dropped: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
