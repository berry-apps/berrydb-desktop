import Foundation

/// Answer to `GET /v1/ai/appstore/account-token`.
struct AppStoreAccountTokenResponse: Decodable, Sendable {
    let token: String
}

/// Successful answer to `POST /v1/ai/topup/appstore`. `status` is
/// `credited`, `duplicate` (credited by an earlier post of the same
/// transaction) or `capped` (a sandbox purchase cut by the server's sandbox
/// credit cap).
public struct AppStoreRedeemResponse: Decodable, Equatable, Sendable {
    public let status: String
    public let balanceMicros: Int64?

    public init(status: String, balanceMicros: Int64?) {
        self.status = status
        self.balanceMicros = balanceMicros
    }

    enum CodingKeys: String, CodingKey {
        case status
        case balanceMicros = "balance_micros"
    }
}

/// Why a purchase is not credited, in the terms the user is shown.
public enum AppStoreRedeemIssue: Equatable, Sendable, CaseIterable {
    /// No token on this Mac, the server no longer knows it, or this device
    /// has not confirmed the account's email with a mailed code.
    case signInRequired
    /// The account has no email, so the server cannot attach credit to it.
    case emailRequired
    /// The purchase carries another BerryDB account's token.
    case otherAccount
    /// The purchase carries no account token, so the server cannot tell
    /// which account bought it.
    case noAccount
    /// The server recorded the purchase but holds it for review.
    case held
    /// Apple refunded the purchase.
    case refunded
    /// The transaction is not one of the consumable credit packs.
    case notCreditable
    /// The account waits to be deleted and accepts no credit meanwhile.
    case pendingDeletion
    /// The server or the network failed; a later attempt can succeed.
    case temporary
    /// StoreKit could not verify the purchase, so it is never posted.
    case unverified
}

/// What to do with a StoreKit transaction after the server answered.
///
/// A consumable stays in `Transaction.unfinished` and is delivered again by
/// `Transaction.updates` until `finish()` is called, so an unfinished
/// transaction is how a purchase survives a failed redeem:
/// https://developer.apple.com/documentation/storekit/transaction/finish()
/// https://developer.apple.com/documentation/storekit/transaction/unfinished
public enum AppStoreRedeemOutcome: Equatable, Sendable {
    /// `capped` is a test (sandbox) purchase the server recorded without
    /// adding credit, because the account reached its limit for test
    /// purchases. It settles the transaction like a credit does.
    case credited(capped: Bool)
    case alreadyCredited
    /// Not credited now; the transaction stays unfinished and is redeemed
    /// again later.
    case keep(AppStoreRedeemIssue)
    /// Settled without credit (a revoked purchase); the transaction is
    /// finished so it stops coming back.
    case discard(AppStoreRedeemIssue)

    public var finishesTransaction: Bool {
        switch self {
        case .credited, .alreadyCredited, .discard: true
        case .keep: false
        }
    }

    /// Follows the finish contract the BerryDB server documents for
    /// `POST /v1/ai/topup/appstore`: finish on a 200 (`credited`,
    /// `duplicate`, `capped`) and on 400 `transaction_revoked`; leave every
    /// other answer unfinished, 409 `refunded` and `held` included. The
    /// server credits a refund that is later reversed, or a held purchase
    /// whose refusal is resolved, when the same transaction is delivered
    /// again, which only happens while it is unfinished. Anything unknown is
    /// kept too: Apple has charged the user, and finishing a transaction the
    /// server did not record would lose the credit for good.
    public static func from(_ result: Result<AppStoreRedeemResponse, any Error>) -> AppStoreRedeemOutcome {
        switch result {
        case .success(let response):
            switch response.status {
            case "credited": return .credited(capped: false)
            case "capped": return .credited(capped: true)
            case "duplicate": return .alreadyCredited
            default: return .keep(.temporary)
            }
        case .failure(let error):
            guard let apiError = error as? APIError else { return .keep(.temporary) }
            switch apiError.code {
            case "transaction_revoked": return .discard(.refunded)
            case "refunded": return .keep(.refunded)
            case "not_consumable", "invalid_environment": return .keep(.notCreditable)
            case "plan_required", LicenseManager.signInRequiredCode: return .keep(.signInRequired)
            case "email_required": return .keep(.emailRequired)
            // The server records nothing for another account's token, so
            // that account can still redeem the purchase.
            case "account_token_mismatch": return .keep(.otherAccount)
            // Recorded as held by the server; kept so a later delivery can
            // still be credited once support resolves it.
            case "account_token_missing": return .keep(.noAccount)
            // A held purchase is released to its buyer when the same
            // transaction is posted again after the refusal stops applying.
            case "held", "unknown_product": return .keep(.held)
            case APIError.accountPendingDeletion: return .keep(.pendingDeletion)
            // `invalid_transaction` also covers a verification fault on the
            // server, so it is retried rather than dropped.
            default: return .keep(.temporary)
            }
        }
    }
}
