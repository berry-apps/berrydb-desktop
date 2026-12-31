import Foundation

/// Successful activation/trial response.
public struct ActivationResponse: Decodable, Sendable {
    public let license: String
    public let apiToken: String
    public let plan: String
    public let exp: Int64

    enum CodingKeys: String, CodingKey {
        case license, plan, exp
        case apiToken = "api_token"
    }
}

/// Response to a topup request.
public struct TopupResponse: Decodable, Sendable {
    public let checkoutURL: String

    enum CodingKeys: String, CodingKey {
        case checkoutURL = "checkout_url"
    }
}

/// Stable API error — the client shows behavior by `code`, never parses the
/// message (point 4).
public struct APIError: Error, Equatable, Sendable, Decodable {
    public let code: String
    public let message: String
    /// Unix time at which an account pending deletion is purged. Sent only
    /// with `code == "account_pending_deletion"`.
    public let purgeAt: Int64?

    public init(code: String, message: String, purgeAt: Int64? = nil) {
        self.code = code
        self.message = message
        self.purgeAt = purgeAt
    }

    enum CodingKeys: String, CodingKey {
        case code, error, message
        case purgeAt = "purge_at"
    }

    /// Older routes send the stable code as `code`; the sign-in routes send
    /// it only as `error`. Either one is the code the client renders by.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let code = try container.decodeIfPresent(String.self, forKey: .code) {
            self.code = code
        } else {
            self.code = try container.decode(String.self, forKey: .error)
        }
        message = try container.decodeIfPresent(String.self, forKey: .message) ?? ""
        purgeAt = try container.decodeIfPresent(Int64.self, forKey: .purgeAt)
    }

    /// Code of the answer every bearer route gives while the token's account
    /// waits to be purged. The token is suspended, not revoked for good: a
    /// cancelled deletion makes it valid again.
    public static let accountPendingDeletion = "account_pending_deletion"

    public var isAccountPendingDeletion: Bool { code == Self.accountPendingDeletion }

    public var purgeDate: Date? {
        purgeAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }
}

/// Answer to a request for an emailed confirmation code.
public struct EmailCodeResponse: Decodable, Sendable, Equatable {
    public let status: String
}

/// Answer to a request for a sign-in code. The server gives the same answer
/// for every well-formed address, so it never tells whether an account exists.
public struct SignInCodeResponse: Decodable, Sendable, Equatable {
    public let status: String
    public let expiresInSeconds: Int?
    /// How long a new trial lasts. Not whether this address gets one.
    public let trialDays: Int?
    /// Handed on to `LicenseWording.trialNote`. BerryDB's own text does not
    /// depend on it.
    public let trialUnlocks: Bool?

    enum CodingKeys: String, CodingKey {
        case status
        case expiresInSeconds = "expires_in_seconds"
        case trialDays = "trial_days"
        case trialUnlocks = "trial_unlocks"
    }
}

/// The part of `GET /v1/ai/balance` the license layer reads: enough to tell
/// when bought credit has landed, and whether this device has proved its
/// email.
public struct AICreditBalance: Decodable, Sendable, Equatable {
    public let balanceMicros: Int64
    /// Credit ever paid into the account: the paid wallet's `limit`. Nil
    /// from a server that sends no wallets, or for an account that never paid.
    public let paidCreditMicros: Int64?
    /// False while this device has not confirmed its email with a code; the
    /// server then reports no paid balance for it. A server that predates
    /// the field never makes that distinction, so its absence reads as true.
    public let verified: Bool

    public init(balanceMicros: Int64, paidCreditMicros: Int64?, verified: Bool) {
        self.balanceMicros = balanceMicros
        self.paidCreditMicros = paidCreditMicros
        self.verified = verified
    }

    private struct Wallet: Decodable {
        let kind: String
        let limit: Int64
    }

    enum CodingKeys: String, CodingKey {
        case balanceMicros = "balance_micros"
        case wallets, verified
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        balanceMicros = try container.decode(Int64.self, forKey: .balanceMicros)
        let wallets = (try? container.decodeIfPresent([Wallet].self, forKey: .wallets)) ?? []
        paidCreditMicros = wallets.first { $0.kind == "paid" }?.limit
        verified = try container.decodeIfPresent(Bool.self, forKey: .verified) ?? true
    }
}

/// Answer to a confirmed deletion: the account is suspended now and purged
/// at `purgeAfter` unless the deletion is cancelled first.
public struct AccountDeletionResponse: Decodable, Sendable, Equatable {
    public let status: String
    public let requestedAt: Int64
    public let purgeAfter: Int64

    enum CodingKeys: String, CodingKey {
        case status
        case requestedAt = "requested_at"
        case purgeAfter = "purge_after"
    }

    public var purgeDate: Date { Date(timeIntervalSince1970: TimeInterval(purgeAfter)) }
}

/// Answer to a cancelled deletion.
public struct AccountRestoreResponse: Decodable, Sendable, Equatable {
    public let status: String
}

public enum LicenseClientError: Error, Equatable {
    case transport
    case badResponse
}

/// Without this, `error.localizedDescription` falls back to Foundation's
/// generic NSError bridging ("The operation couldn't be completed.
/// BerryLicense.LicenseClientError error 0.") — meaningless to a user, and
/// worse, it silently defeats `licenseErrorMessage`'s `"transport"`/
/// `"badResponse"` mapping (BerryUI/LicenseSupport.swift), which matches on
/// this exact string. `errorDescription` returns the bare code, not a
/// human sentence, on purpose — `LicenseManager` treats every error's
/// `localizedDescription` uniformly as a code to look up (mirroring
/// `APIError.code`), and `licenseErrorMessage` is the one place that maps a
/// code to user-facing text (client renders by
/// code).
extension LicenseClientError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .transport: "transport"
        case .badResponse: "badResponse"
        }
    }
}

/// Thin client for berrydb-backend's licensing + pricing endpoints. Networking
/// is isolated here so the rest of the app depends only on the results.
public struct LicenseClient: Sendable {
    /// Nil in a copy built without the service's address (`BerryService`).
    public let baseURL: URL?
    private let session: ServiceSession

    public init(baseURL: URL?, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = ServiceSession(session)
    }

    public func activate(key: String, deviceHash: String, appVersion: String) async throws -> ActivationResponse {
        try await post("/v1/licenses/activate", body: [
            "key": key, "device_hash": deviceHash, "app_version": appVersion,
        ])
    }

    /// After a Paddle checkout, fetch the license the webhook granted this
 /// device. Throws `no_subscription` (404) until
    /// the payment webhook has landed.
    public func licenseByDevice(deviceHash: String) async throws -> ActivationResponse {
        try await post("/v1/licenses/by-device", body: ["device_hash": deviceHash])
    }

 /// Restore a purchase by the email used at checkout
    /// — the fallback when the checkout didn't carry a device hash.
    public func licenseByEmail(email: String, deviceHash: String) async throws -> ActivationResponse {
        try await post("/v1/licenses/by-email", body: ["email": email, "device_hash": deviceHash])
    }

 /// Re-issues a fresh signed blob for a live token.
    /// Bearer-authenticated; an unknown token throws `APIError(plan_required)`.
    public func refresh(token: String) async throws -> ActivationResponse {
        try await post("/v1/licenses/refresh", body: [:], bearer: token)
    }

 /// Starts an AI-credit deposit: opens a
    /// Paddle checkout for a custom amount. The returned URL already carries
    /// this device's binding as Paddle `custom_data` (set server-side at
    /// transaction creation) — unlike the old Subscribe flow, the caller
    /// doesn't need to append anything to it. Bearer-authenticated; the
    /// backend rejects an amount below its admin-configured minimum with
    /// `APIError(code: "amount_too_small")`.
    public func topup(amountCents: Int, token: String) async throws -> TopupResponse {
        try await post("/v1/ai/topup", body: ["amount_cents": amountCents], bearer: token)
    }

    /// Mails a sign-in code to `email`. Confirming it binds this device to
    /// the account for that email, or starts a trial for an address the
    /// server has not seen.
    public func requestSignInCode(email: String, deviceHash: String) async throws -> SignInCodeResponse {
        try await post("/v1/account/signin/code", body: ["email": email, "device_hash": deviceHash])
    }

    /// Exchanges the mailed code for the account's license, in the same
    /// shape activation and trial return. The plan can be "trial", "topup"
    /// or a key's plan.
    public func confirmSignIn(email: String, code: String, deviceHash: String) async throws -> ActivationResponse {
        try await post("/v1/account/signin/confirm", body: [
            "email": email, "device_hash": deviceHash, "code": code,
        ])
    }

    /// The AI balance of the token's account, read by the top-up poll to
    /// see a payment land. Bearer-authenticated; an unconfirmed device is
    /// answered with no paid balance and `verified: false`.
    public func aiBalance(token: String) async throws -> AICreditBalance {
        try await get("/v1/ai/balance", bearer: token)
    }

    /// Mails a deletion code to the token's email. Bearer-authenticated.
    public func requestDeletionCode(token: String) async throws -> EmailCodeResponse {
        try await post("/v1/account/deletion/code", body: [:], bearer: token)
    }

    /// Confirms the deletion with the mailed code. Every token of the account
    /// stops working once this succeeds.
    public func confirmDeletion(code: String, token: String) async throws -> AccountDeletionResponse {
        try await post("/v1/account/deletion/confirm", body: ["code": code], bearer: token)
    }

    /// Asks for a cancel code. Sent without a token, because the account's
    /// tokens are suspended while the deletion is pending. The answer is the
    /// same whether or not a deletion is pending for `email`.
    public func requestCancelDeletionCode(email: String) async throws -> EmailCodeResponse {
        try await post("/v1/account/deletion/cancel/code", body: ["email": email])
    }

    /// Cancels a pending deletion with the mailed code; the suspended tokens
    /// work again.
    public func confirmCancelDeletion(email: String, code: String) async throws -> AccountRestoreResponse {
        try await post("/v1/account/deletion/cancel/confirm", body: ["email": email, "code": code])
    }

    /// The `appAccountToken` StoreKit attaches to a purchase, so the server
    /// can tell which BerryDB account bought it. Bearer-authenticated; a
    /// signed-out device gets `plan_required`, an account without an email
    /// `email_required`.
    public func appStoreAccountToken(token: String) async throws -> UUID {
        let response: AppStoreAccountTokenResponse = try await get("/v1/ai/appstore/account-token", bearer: token)
        guard let uuid = UUID(uuidString: response.token) else { throw LicenseClientError.badResponse }
        return uuid
    }

    /// Hands a StoreKit signed transaction (its JWS) to the server, which
    /// verifies it with Apple's certificate chain and credits its pack once.
    /// `AppStoreRedeemOutcome.from` turns the answer into whether the
    /// transaction may be finished.
    public func redeemAppStore(signedTransaction: String, token: String) async throws -> AppStoreRedeemResponse {
        try await post("/v1/ai/topup/appstore", body: ["signed_transaction": signedTransaction], bearer: token)
    }

    private func makeRequest(_ path: String) throws -> URLRequest {
        guard let baseURL else { throw ServiceRequestError.noAddress }
        return URLRequest(url: baseURL.appendingPathComponent(String(path.dropFirst())))
    }

    private func get<T: Decodable>(_ path: String, bearer: String? = nil) async throws -> T {
        var request = try makeRequest(path)
        request.httpMethod = "GET"
        if let bearer {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        return try await send(request)
    }

    private func post<T: Decodable>(_ path: String, body: [String: Any], bearer: String? = nil) async throws -> T {
        var request = try makeRequest(path)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let bearer {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await send(request)
    }

    private func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as ServiceRequestError {
            throw error
        } catch {
            throw LicenseClientError.transport
        }
        guard let http = response as? HTTPURLResponse else { throw LicenseClientError.badResponse }
        if (200..<300).contains(http.statusCode) {
            return try JSONDecoder().decode(T.self, from: data)
        }
        // Non-2xx carries a stable { code, message } body; the pending-deletion
        // answer adds `purge_at`.
        if let apiError = try? JSONDecoder().decode(APIError.self, from: data) {
            throw apiError
        }
        throw LicenseClientError.badResponse
    }
}
