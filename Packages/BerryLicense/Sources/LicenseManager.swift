import BerryAppGroup
import CryptoKit
import Foundation
import Observation

/// License lifecycle state.
public enum LicenseStatus: Equatable, Sendable {
    /// No license installed — running unlicensed.
    case none
    case trial(daysLeft: Int)
    case active(plan: String, daysLeft: Int)
    /// Past expiry but within the 14-day grace window — runs normally, nudges.
    case grace(plan: String, daysOver: Int)
    /// A free trial that ran out (never a paid/admin plan) — same
    /// feature-lockout as `.fallback` but kept as its own case so the UI can
    /// say "your trial ended" instead of the unrelated "Fallback mode"
    /// label, which used to fire here too and read as an error state rather
 /// than an expected, actionable one.
    case trialExpired(version: String)
    /// Past grace on a paid/admin plan — local-only features of `version`, AI off.
    case fallback(version: String)

    /// Whether paid/AI features are unlocked right now.
    public var isEntitled: Bool {
        switch self {
        case .active, .grace, .trial: true
        case .none, .trialExpired, .fallback: false
        }
    }
}

/// An account the server will purge at `purgeAt` unless the deletion is
/// cancelled first. `purgeAt` is nil when the answer carried no date.
public struct PendingDeletion: Equatable, Sendable {
    public let purgeAt: Date?

    public init(purgeAt: Date?) {
        self.purgeAt = purgeAt
    }
}

/// Named paid capabilities carried in the license blob's `entitlements`
/// Strings match what berrydb-backend signs.
public enum LicenseFeature {
    /// AI agent.
    public static let ai = "ai"
    /// Database Intelligence — DSG harvest, analyzers, Graph Explorer.
    public static let intelligence = "intelligence"
}

/// Owns the installed license, verifies it offline, and drives activation
/// against berrydb-backend. `@MainActor @Observable` so the UI reacts to state.
@MainActor
@Observable
public final class LicenseManager {
    /// `lastError` when a sign-in answer was issued for another device hash.
    /// Public so the UI can match it and show its own wording.
    public nonisolated static let boundToDifferentDeviceError = "License is bound to a different device"

 /// Grace window after expiry.
    public nonisolated static let graceDays = 14

    public private(set) var status: LicenseStatus = .none
    public private(set) var payload: LicensePayload?
    public private(set) var lastError: String?
    /// Set when the server answers that this account is scheduled for
    /// deletion. The stored token and blob are kept: a cancelled deletion
    /// makes the same token valid again.
    public private(set) var pendingDeletion: PendingDeletion?
    /// Read by `canSignOut`. The Keychain tells no view that a token is gone,
    /// and without a license `clear` changes no other property.
    private var storedLicenseRemovals = 0

    private let publicKey: Curve25519.Signing.PublicKey
    private let client: LicenseClient
    private let appVersion: String

    public init(
        client: LicenseClient,
        publicKeyBase64: String = BerryService.current?.licenseKeyBase64 ?? "",
        appVersion: String = "1.0"
    ) {
        self.client = client
        self.appVersion = appVersion
        // Without a usable key the key of a fresh pair, which no license is
        // signed with.
        self.publicKey = (try? Self.publicKey(fromBase64: publicKeyBase64))
            ?? Curve25519.Signing.PrivateKey().publicKey
        loadInstalled()
    }

    /// Whether the installed license unlocks a named feature.
    ///
    /// The original tier gating (trial unlocks everything; a paid license
    /// deferred to the signed blob's `entitlements`; `none`/`fallback`
    /// unlocked nothing) is deliberately removed — every feature is
    /// unconditionally available regardless of license status, entitlements,
    /// or whether a license is installed at all. This was a considered
    /// product decision (not an oversight): Database Intelligence
    /// (`LicenseFeature.intelligence` — DSG harvest/analyzer/Graph
    /// Explorer/Time Machine) is no longer sold as a separate tier above
    /// "pro"/"ai"; every gate reading this function unlocks together.
    public func hasFeature(_ feature: String) -> Bool {
        Self.hasFeature(feature, status: status, entitlements: payload?.entitlements ?? [])
    }

    nonisolated static func hasFeature(
        _ feature: String, status: LicenseStatus, entitlements: [String]
    ) -> Bool {
        // Every parameter is ignored — see the doc comment above. The
        // signature stays as-is for source compatibility with the existing
        // call sites and their tests.
        true
    }

    // MARK: - Activation

    public func activate(key: String) async {
        await run { try await self.client.activate(key: key, deviceHash: DeviceID.deviceHash(), appVersion: self.appVersion) }
    }

 /// Restore a Paddle purchase by the email used at checkout — the
    /// fallback when the checkout didn't carry a device hash.
    public func restorePurchase(email: String) async {
        await run { try await self.client.licenseByEmail(email: email, deviceHash: DeviceID.deviceHash()) }
    }

    /// `lastError` when the service named a payment page the app must not open.
    public nonisolated static let unknownPaymentPageCode = "unknown_payment_page"

    /// True while `awaitTopup` is polling after opening a Paddle checkout
    /// for AI credit.
    public private(set) var isAwaitingTopup = false

    /// Same reasoning as `beginAwaitingSubscription` — call synchronously
    /// from the "Add Credit" tap handler, before creating the `Task` that
    /// awaits `awaitTopup()`.
    public func beginAwaitingTopup() {
        guard !isAwaitingTopup else { return }
        isAwaitingTopup = true
    }

    /// After opening the top-up checkout, polls the AI balance until the
    /// payment lands, then refreshes the license once, so a trial the
    /// server moved to the "topup" plan installs its new license. The plan
    /// name cannot be the signal: a device signed in to an account that
    /// already holds credit has a "topup" license before it pays, so a poll
    /// that waited for that plan ended before the payment arrived. The first
    /// read is the baseline. Stops on success or an unexpected error. When
    /// the poll times out it still refreshes the license once, since a
    /// payment can land between two reads without the balance showing it.
    public func awaitTopup(pollSeconds: UInt64 = 4, maxAttempts: Int = 60) async {
        guard let token = LicenseKeychain.readToken() else {
            // The tap handler set the flag before this call.
            isAwaitingTopup = false
            return
        }
        await awaitTopup(token: token, pollSeconds: pollSeconds, maxAttempts: maxAttempts)
    }

    func awaitTopup(token: String, pollSeconds: UInt64, maxAttempts: Int) async {
        beginAwaitingTopup()
        defer { isAwaitingTopup = false }
        var baseline: AICreditBalance?
        for attempt in 0..<maxAttempts {
            if Task.isCancelled { return }
            do {
                let balance = try await client.aiBalance(token: token)
                if let baseline, Self.creditLanded(from: baseline, to: balance) {
                    await refresh(token: token)
                    return
                }
                if baseline == nil { baseline = balance }
                if attempt < maxAttempts - 1 {
                    try? await Task.sleep(nanoseconds: pollSeconds * 1_000_000_000)
                }
            } catch {
                if let apiError = error as? APIError { notePendingDeletion(apiError) }
                lastError = (error as? APIError)?.code ?? error.localizedDescription
                return
            }
        }
        // A payment that lands between two reads, or a balance read that
        // never saw it rise, still reaches the license this way.
        if !Task.isCancelled { await refresh(token: token) }
    }

    /// The paid wallet's lifetime credit only grows with a payment, so AI
    /// spent while waiting cannot hide one. A server without wallets leaves
    /// only the balance to compare.
    nonisolated static func creditLanded(from before: AICreditBalance, to after: AICreditBalance) -> Bool {
        switch (before.paidCreditMicros, after.paidCreditMicros) {
        case let (old?, new?): new > old
        case (nil, _?): true
        default: after.balanceMicros > before.balanceMicros
        }
    }

 /// Starts an AI-credit topup: asks the
    /// backend to open a Paddle checkout for `amountCents`. Returns the
    /// checkout URL to open, or nil (with `lastError` set) on failure — e.g.
    /// below the admin-configured minimum (`amount_too_small`).
    ///
    /// An address `BerryService.paymentPage` does not know is a failure too.
    public func startTopup(amountCents: Int) async -> URL? {
        // A real installed token only (like `refreshNow`/`awaitTopup`, not
        // `apiToken()`'s development token): a topup binds to this
        // specific token's device via the webhook, and the development
        // token has no stable identity to receive it.
        guard let token = LicenseKeychain.readToken() else {
            lastError = "plan_required"
            return nil
        }
        return await startTopup(amountCents: amountCents, token: token)
    }

    func startTopup(amountCents: Int, token: String) async -> URL? {
        lastError = nil
        do {
            let response = try await client.topup(amountCents: amountCents, token: token)
            guard let page = BerryService.paymentPage(response.checkoutURL, service: client.baseURL) else {
                lastError = Self.unknownPaymentPageCode
                return nil
            }
            return page
        } catch let error as APIError {
            notePendingDeletion(error)
            lastError = error.code
            // Credit bought by an unconfirmed device would not show on it,
            // so the server refuses the checkout until the code is confirmed.
            // The refusal mails nothing; the sheet asks for the code.
            if error.code == Self.signInRequiredCode {
                markSignInRequired(email: payload?.email)
            }
            return nil
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    // MARK: - Sign in with an emailed code

    /// Where the email sign-in stands. Held here rather than in the License
    /// sheet: the AI panel and the App Store purchase flow move it to the
    /// code step while the sheet is closed, and the sheet starts from fresh
    /// state on every presentation.
    public enum SignInStep: Equatable, Sendable {
        case email
        /// A code was mailed to `email`.
        case code(email: String)
    }

    public private(set) var signInStep: SignInStep = .email

    /// The answer to the last request for a code. The code step reads the
    /// length of a trial from it, because confirming the code starts one.
    public private(set) var signInCodeResponse: SignInCodeResponse?

    /// Set once a server answered `signin_required`: this device has not
    /// confirmed the account's email, so the License sheet offers sign-in
    /// even for a status that otherwise hides it.
    public private(set) var signInRequired = false

    /// The address a refusal named, for the email field to start with.
    public private(set) var signInEmailSuggestion: String?

    /// When the code on the code step stops being accepted, from the
    /// server's `expires_in_seconds`.
    private var signInCodeExpiry: Date?

    /// The answer AI routes, top-up and the App Store routes give (403) for
    /// a device that has not confirmed its email.
    public nonisolated static let signInRequiredCode = "signin_required"

    public func sendSignInCode(email: String, now: Date = Date()) async {
        lastError = nil
        do {
            let response = try await client.requestSignInCode(email: email, deviceHash: DeviceID.deviceHash())
            signInStep = .code(email: email)
            signInCodeResponse = response
            // Without a lifetime the code counts as expired at once, so a
            // later request for the same address is never held back.
            signInCodeExpiry = now.addingTimeInterval(TimeInterval(response.expiresInSeconds ?? 0))
        } catch let error as APIError {
            lastError = error.code
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Whether the code step shows a code mailed to `email` that the server
    /// still accepts.
    public func hasLiveSignInCode(for email: String, now: Date = Date()) -> Bool {
        guard signInStep == .code(email: email), let signInCodeExpiry else { return false }
        return now < signInCodeExpiry
    }

    /// Confirms the mailed code and installs the license it returns, the
    /// same way activation does. A new address gets a trial.
    public func signIn(email: String, code: String) async {
        let digits = Self.signInCodeDigits(code)
        await run {
            try await self.client.confirmSignIn(email: email, code: digits, deviceHash: DeviceID.deviceHash())
        }
        guard lastError == nil else { return }
        resetSignIn()
    }

    /// The digits of a typed or pasted code. Mail clients and people group
    /// long codes with spaces or dashes; the server compares digits only.
    public nonisolated static func signInCodeDigits(_ code: String) -> String {
        String(code.filter { $0.isASCII && $0.isNumber })
    }

    /// Back to the email field, for a code sent to the wrong address.
    public func changeSignInEmail() {
        signInStep = .email
        signInCodeExpiry = nil
        lastError = nil
    }

    /// Records a `signin_required` answer without mailing anything: the
    /// sheet shows the email step with `email` filled in, and the code is
    /// sent only when the user asks for it. Refusals arrive from background
    /// work too (a purchase redeemed at launch, a top-up check), and each
    /// code request counts against the server's rate limit. A live code for
    /// the same address keeps its code step.
    public func markSignInRequired(email: String?, now: Date = Date()) {
        signInRequired = true
        let email = (email ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !email.isEmpty { signInEmailSuggestion = email }
        if case .code(let shown) = signInStep, email.isEmpty || shown == email,
           hasLiveSignInCode(for: shown, now: now) {
            return
        }
        signInStep = .email
        signInCodeExpiry = nil
    }

    /// For a control whose label says it signs in: records the refusal and
    /// mails a code to `email`, unless a code mailed to it is still live.
    /// Without an address the sheet asks for one.
    public func requireSignIn(email: String?, now: Date = Date()) async {
        markSignInRequired(email: email, now: now)
        let email = (email ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty, !hasLiveSignInCode(for: email, now: now) else { return }
        await sendSignInCode(email: email, now: now)
    }

    private func resetSignIn() {
        signInStep = .email
        signInRequired = false
        signInEmailSuggestion = nil
        signInCodeExpiry = nil
    }

    /// One-shot: pull a subscription the backend has already granted this device
 /// Covers the case where the post-checkout poll
    /// timed out or the app was reopened after paying — the license shows up
    /// without re-subscribing. Silent when there's nothing yet (no_subscription)
    /// or on transport failure; never downgrades the current status.
    public func syncFromBackend() async {
        do {
            let response = try await client.licenseByDevice(deviceHash: DeviceID.deviceHash())
            let verified = try LicenseBlob.verify(response.license, publicKey: publicKey)
            guard verified.deviceHash == DeviceID.deviceHash() else { return }
            try? Self.persist(blob: response.license)
            LicenseKeychain.saveToken(response.apiToken)
            payload = verified
            status = Self.status(for: verified)
            lastError = nil
            pendingDeletion = nil
        } catch {
            // no_subscription / transport — keep the current offline status.
            if let apiError = error as? APIError { notePendingDeletion(apiError) }
        }
    }

 /// Refresh window before expiry: renew the offline
    /// blob a few days early so a lapsed network doesn't drop the user to grace.
    public nonisolated static let refreshWindow: TimeInterval = 3 * 86_400

    /// Refreshes the license blob when it is close to expiry (or already past
    /// it). No-op without an installed license + token, or when the blob is
    /// comfortably valid. Transport failure keeps the current offline status.
    public func refreshIfNeeded(now: Date = Date()) async {
        guard let payload, LicenseKeychain.readToken() != nil else { return }
        guard Self.shouldRefresh(exp: payload.exp, window: Self.refreshWindow, now: now) else { return }
        await refreshNow()
    }

    /// Forces a refresh against the backend and re-verifies the returned blob.
    /// Unlike `activate`/`signIn`/`restorePurchase`, a definitive rejection
 /// here means the license already installed
    /// is no longer honored — revoked key/device, not just "couldn't reach the
    /// server" — so it clears the stale cached blob instead of leaving
    /// `status` showing whatever it was before this call.
    public func refreshNow() async {
        guard let token = LicenseKeychain.readToken() else { return }
        await refresh(token: token)
    }

    func refresh(token: String) async {
        await run({ try await self.client.refresh(token: token) }, clearOnDefinitiveRejection: true)
    }

    /// Replaces `clear()` when a refresh is definitively rejected, so a test
    /// can observe the rejection without deleting the Keychain token and
    /// license file of whoever runs it.
    var clearOnRejection: (() -> Void)?

    /// Replaces writing the blob file and the Keychain token after a
    /// successful activation or refresh, for the same reason.
    var persistInstalled: ((_ blob: String, _ token: String) -> Void)?

    private func store(_ response: ActivationResponse) {
        if let persistInstalled {
            persistInstalled(response.license, response.apiToken)
        } else {
            try? Self.persist(blob: response.license)
            LicenseKeychain.saveToken(response.apiToken)
        }
    }

    nonisolated static func shouldRefresh(exp: Int64, window: TimeInterval, now: Date = Date()) -> Bool {
        Double(exp) - now.timeIntervalSince1970 <= window
    }

    /// Bearer token for the AI gateway, minted at activation and stored in
    /// the Keychain. Nil until activated; a debug build then has the token
    /// that a berrydb-api under development accepts.
    public nonisolated static func apiToken() -> String? {
        #if DEBUG
        return LicenseKeychain.readToken() ?? "dev-token"
        #else
        return LicenseKeychain.readToken()
        #endif
    }

    /// Whether there's anything locally installed worth offering to sign out
    /// of — the blob file, a Keychain token, or both. Deliberately NOT
    /// `status.isEntitled`: the blob and the Keychain token are two
    /// separately-persisted things (`loadInstalled()`'s `try?` silently
    /// falls to `.none` on any verify failure, e.g. a stale build checking
    /// a real blob against the wrong key) and can fall out of sync — a
    /// non-entitled status is exactly the moment a user most needs Sign Out
    /// (an expired trial, or recovering from a stuck mismatch like that),
    /// so gating the button on entitlement hides it exactly when it's
    /// needed most.
    public var canSignOut: Bool { canSignOut(hasStoredToken: LicenseKeychain.readToken() != nil) }

    func canSignOut(hasStoredToken: @autoclosure () -> Bool) -> Bool {
        _ = storedLicenseRemovals
        return payload != nil || hasStoredToken()
    }

    /// The Keychain token, without `apiToken()`'s development fallback, for
    /// calls that act on the signed-in account itself.
    public nonisolated static func storedToken() -> String? {
        LicenseKeychain.readToken()
    }

    /// Records what a bearer call made outside this manager learned about
    /// the account: `pending` when it was answered with the pending-deletion
    /// body, nil when it succeeded. A success clears the pending state only
    /// for the stored token, because a deletion cancelled on another Mac or
    /// by support restores that token without any call through this manager,
    /// while a success for the development fallback token says nothing
    /// about this account.
    public func noteAccountState(
        _ pending: PendingDeletion?, answeredFor token: String,
        storedToken: String? = LicenseManager.storedToken()
    ) {
        if let pending {
            pendingDeletion = pending
        } else if pendingDeletion != nil, token == storedToken {
            pendingDeletion = nil
        }
    }

    func notePendingDeletion(_ error: APIError) {
        guard error.isAccountPendingDeletion else { return }
        pendingDeletion = PendingDeletion(purgeAt: error.purgeDate)
    }

    /// Records a deletion this Mac confirmed. The suspended token stays in
    /// the Keychain: a cancel restores exactly the tokens the deletion
    /// suspended, and a top-up account has no other way back to its credit
    /// (the device lookup only finds accounts with a license key, and a new
    /// trial for an ended trial is issued already expired).
    public func markPendingDeletion(purgeAt: Date) {
        pendingDeletion = PendingDeletion(purgeAt: purgeAt)
    }

    /// After a cancelled deletion: drops the pending state and fetches a
    /// fresh blob. A token still stored here works again, so it refreshes
    /// with it; without one, only the device lookup is left.
    public func resyncAfterRestoredAccount() async {
        await resyncAfterRestoredAccount(storedToken: Self.storedToken())
    }

    func resyncAfterRestoredAccount(storedToken: String?) async {
        pendingDeletion = nil
        if let storedToken {
            await refresh(token: storedToken)
        } else {
            await syncFromBackend()
        }
    }

    /// Removes the installed license (sign out / deactivate locally).
    public func clear() {
        try? FileManager.default.removeItem(at: Self.blobURL())
        LicenseKeychain.deleteToken()
        forgetLicense()
    }

    /// The part of `clear` in memory, once nothing is stored any more.
    func forgetLicense() {
        storedLicenseRemovals += 1
        payload = nil
        status = .none
        pendingDeletion = nil
        resetSignIn()
    }

    private func run(
        _ activate: @escaping () async throws -> ActivationResponse,
        clearOnDefinitiveRejection: Bool = false
    ) async {
        lastError = nil
        do {
            let response = try await activate()
            let verified = try LicenseBlob.verify(response.license, publicKey: publicKey)
            guard verified.deviceHash == DeviceID.deviceHash() else {
                lastError = Self.boundToDifferentDeviceError
                return
            }
            store(response)
            payload = verified
            status = Self.status(for: verified)
            pendingDeletion = nil
        } catch let error as APIError {
            lastError = error.code
            // Not a definitive rejection: the account can still be restored
            // until its purge date, and the restore reuses this token.
            notePendingDeletion(error)
            if clearOnDefinitiveRejection, Self.isDefinitiveRejection(error) {
                if let clearOnRejection { clearOnRejection() } else { clear() }
            }
        } catch let error as LicenseVerifyError {
            // A stable code, same convention as APIError.code above — the
            // default catch-all's `error.localizedDescription` produced
            // Swift's generic NSError bridging text ("The operation
            // couldn't be completed. (BerryLicense.LicenseVerifyError error
            // 2.)"), unreadable to a user reporting the bug and unmappable
            // by LicenseSupport.licenseErrorMessage's code switch, which
            // just passed it through raw.
            lastError = {
                switch error {
                case .malformed: "license_verify_malformed"
                case .badBase64: "license_verify_bad_base64"
                case .badSignature: "license_verify_bad_signature"
                case .badPayload: "license_verify_bad_payload"
                }
            }()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Whether a failed request means the backend has definitively rejected
    /// this token (revoked key/device) rather than the request merely failing
    /// to reach it. `plan_required` is the stable code `/v1/licenses/refresh`
    /// returns for an unknown/revoked token (`LicenseClient.refresh`); nothing
    /// else (a different `APIError` code, or a transport failure that never
    /// reaches this catch clause at all) should be treated as a rejection —
    /// staying silent on those is what lets the app work fully offline.
    nonisolated static func isDefinitiveRejection(_ error: APIError) -> Bool {
        error.code == "plan_required"
    }

    /// Re-reads the license file after another manager in this process
    /// stored a fresh one, such as the App Store controller's refresh after
    /// a credit. A file that does not verify leaves the current state.
    public func reloadInstalled() {
        guard let token = try? String(contentsOf: Self.blobURL(), encoding: .utf8),
              let verified = try? LicenseBlob.verify(token, publicKey: publicKey),
              verified.deviceHash == DeviceID.deviceHash()
        else { return }
        payload = verified
        status = Self.status(for: verified)
    }

    // MARK: - Load installed

    private func loadInstalled() {
        guard let token = try? String(contentsOf: Self.blobURL(), encoding: .utf8),
              let verified = try? LicenseBlob.verify(token, publicKey: publicKey),
              verified.deviceHash == DeviceID.deviceHash()
        else {
            status = .none
            return
        }
        payload = verified
        status = Self.status(for: verified)
    }

    // MARK: - Pure state computation (testable)

    nonisolated static func status(for payload: LicensePayload?, now: Date = Date()) -> LicenseStatus {
        guard let payload else { return .none }
        let secondsLeft = payload.exp - Int64(now.timeIntervalSince1970)
        let daysLeft = Int((Double(secondsLeft) / 86_400).rounded(.up))
        if payload.plan == "trial" {
            return secondsLeft > 0
                ? .trial(daysLeft: max(daysLeft, 0))
                : .trialExpired(version: payload.fallbackVer)
        }
        if secondsLeft > 0 {
            return .active(plan: payload.plan, daysLeft: max(daysLeft, 0))
        }
        let daysOver = Int((Double(-secondsLeft) / 86_400).rounded(.up))
        return daysOver <= graceDays
            ? .grace(plan: payload.plan, daysOver: daysOver)
            : .fallback(version: payload.fallbackVer)
    }

    nonisolated static func publicKey(fromBase64 base64: String) throws -> Curve25519.Signing.PublicKey {
        guard let data = Data(base64Encoded: base64) else { throw LicenseVerifyError.badBase64 }
        return try Curve25519.Signing.PublicKey(rawRepresentation: data)
    }

    // MARK: - Persistence

    static func blobURL() throws -> URL {
        let dir = DataDirectory.current()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("license.blob")
    }

    static func persist(blob: String) throws {
        try blob.write(to: try blobURL(), atomically: true, encoding: .utf8)
    }
}
