import CryptoKit
import Foundation
import Observation
import Testing
import os

@testable import BerryLicense

/// In-process HTTP stub for `LicenseClient`, keyed by host so each test owns
/// its answers. A private copy, like the other test files' stubs.
private final class SignInStubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, Data?) -> (Int, String)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]

    static func session(host: String, handler: @escaping Handler) -> URLSession {
        lock.withLock { handlers[host] = handler }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SignInStubURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return lock.withLock { handlers[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let handler = Self.lock.withLock({ Self.handlers[host] })
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (status, body) = handler(request, Self.body(of: request))
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// URLSession hands a protocol the body as a stream, not `httpBody`.
    private static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

private struct SeenRequest: Sendable {
    let path: String
    let body: [String: String]
}

private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [SeenRequest] = []
    var requests: [SeenRequest] { lock.withLock { _requests } }
    var paths: [String] { requests.map(\.path) }

    func record(_ request: URLRequest, _ body: Data?) {
        let decoded = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] } ?? [:]
        lock.withLock { _requests.append(SeenRequest(path: request.url?.path ?? "", body: decoded)) }
    }

    /// How many requests went to `path` so far, counted before the current
    /// one is answered.
    func count(_ path: String) -> Int { lock.withLock { _requests.filter { $0.path == path }.count } }
}

private func stubbedClient(
    _ log: RequestLog, answer: @escaping @Sendable (String) -> (Int, String)
) -> LicenseClient {
    let host = "signin-\(UUID().uuidString.lowercased()).invalid"
    let session = SignInStubURLProtocol.session(host: host) { request, body in
        log.record(request, body)
        return answer(request.url?.path ?? "")
    }
    return LicenseClient(baseURL: URL(string: "https://\(host)")!, session: session)
}

private func base64url(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

/// A license for this device, signed with `key`, as the server returns it.
private func activation(_ key: Curve25519.Signing.PrivateKey, plan: String, token: String) throws -> String {
    let json = Data(#"{"plan":"\#(plan)","email":"owner@example.com","device_hash":"\#(DeviceID.deviceHash())","exp":2100000000,"issued_at":0,"fallback_ver":"1.0"}"#.utf8)
    let blob = base64url(json) + "." + base64url(try key.signature(for: json))
    return #"{"license":"\#(blob)","api_token":"\#(token)","plan":"\#(plan)","exp":2100000000}"#
}

@MainActor
private func manager(_ client: LicenseClient, key: Curve25519.Signing.PrivateKey) -> (LicenseManager, () -> [String]) {
    let manager = LicenseManager(client: client, publicKeyBase64: key.publicKey.rawRepresentation.base64EncodedString())
    var stored: [String] = []
    manager.persistInstalled = { _, token in stored.append(token) }
    manager.clearOnRejection = {}
    return (manager, { stored })
}

@MainActor
@Suite("Top-up poll")
struct TopupPollTests {
    /// A device already on the "topup" plan, which every signed-in account
    /// with credit is, used to stop at the first refresh, before the
    /// payment landed. The poll now waits for the paid credit to grow.
    @Test func topupPollWaitsForTheCreditNotThePlan() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let refreshed = try activation(key, plan: "topup", token: "new-token")
        let log = RequestLog()
        let client = stubbedClient(log) { path in
            switch path {
            case "/v1/ai/balance":
                // The third read sees the payment.
                log.count(path) < 3
                    ? (200, #"{"balance_micros":5000000,"wallets":[{"kind":"paid","unit":"micro_usd","limit":10000000,"used":5000000,"level":"ok"}]}"#)
                    : (200, #"{"balance_micros":14990000,"wallets":[{"kind":"paid","unit":"micro_usd","limit":20000000,"used":5010000,"level":"ok"}]}"#)
            default:
                (200, refreshed)
            }
        }
        let (manager, stored) = manager(client, key: key)

        await manager.awaitTopup(token: "topup-token", pollSeconds: 0, maxAttempts: 10)

        #expect(log.paths.filter { $0 == "/v1/ai/balance" }.count == 3)
        #expect(log.paths.last == "/v1/licenses/refresh")
        #expect(stored() == ["new-token"])
        #expect(manager.lastError == nil)
        #expect(!manager.isAwaitingTopup)
    }

    /// A payment that never shows as a rise before the poll gives up still
    /// reaches the license: the poll ends with one refresh.
    @Test func aTimedOutPollStillRefreshesTheLicense() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let refreshed = try activation(key, plan: "topup", token: "new-token")
        let log = RequestLog()
        let client = stubbedClient(log) { path in
            path == "/v1/ai/balance" ? (200, #"{"balance_micros":5000000}"#) : (200, refreshed)
        }
        let (manager, stored) = manager(client, key: key)

        await manager.awaitTopup(token: "topup-token", pollSeconds: 0, maxAttempts: 3)

        #expect(log.paths == ["/v1/ai/balance", "/v1/ai/balance", "/v1/ai/balance", "/v1/licenses/refresh"])
        #expect(stored() == ["new-token"])
    }

    /// A server without wallets still reports the balance itself.
    @Test func withoutWalletsTheBalanceRisingEndsThePoll() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let refreshed = try activation(key, plan: "topup", token: "new-token")
        let log = RequestLog()
        let client = stubbedClient(log) { path in
            switch path {
            case "/v1/ai/balance":
                log.count(path) < 2 ? (200, #"{"balance_micros":0}"#) : (200, #"{"balance_micros":4990000}"#)
            default:
                (200, refreshed)
            }
        }
        let (manager, stored) = manager(client, key: key)

        await manager.awaitTopup(token: "trial-token", pollSeconds: 0, maxAttempts: 10)

        #expect(log.paths == ["/v1/ai/balance", "/v1/ai/balance", "/v1/licenses/refresh"])
        #expect(stored() == ["new-token"])
    }
}

private let codeSent = #"{"status":"code_sent","expires_in_seconds":900}"#

@MainActor
@Suite("Sign in with an emailed code")
struct EmailSignInTests {
    @Test func signInStoresLicenseAndToken() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let confirmed = try activation(key, plan: "topup", token: "account-token")
        let log = RequestLog()
        let client = stubbedClient(log) { path in
            path.hasSuffix("/confirm") ? (200, confirmed) : (200, codeSent)
        }
        let (manager, stored) = manager(client, key: key)

        await manager.sendSignInCode(email: "owner@example.com")
        #expect(manager.signInStep == .code(email: "owner@example.com"))

        // Eight digits, pasted the way a mail client groups them.
        await manager.signIn(email: "owner@example.com", code: " 1234-5678 ")

        let requests = log.requests
        #expect(requests.map(\.path) == ["/v1/account/signin/code", "/v1/account/signin/confirm"])
        #expect(requests[0].body == ["email": "owner@example.com", "device_hash": DeviceID.deviceHash()])
        #expect(requests[1].body == [
            "email": "owner@example.com", "device_hash": DeviceID.deviceHash(), "code": "12345678",
        ])
        #expect(stored() == ["account-token"])
        #expect(manager.lastError == nil)
        #expect(manager.signInStep == .email)
        #expect(manager.payload?.email == "owner@example.com")
        guard case .active(plan: "topup", _) = manager.status else {
            Issue.record("expected the account's top-up license, got \(manager.status)")
            return
        }
    }

    @Test func aFreshEmailSignsInToATrial() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let confirmed = try activation(key, plan: "trial", token: "trial-token")
        let client = stubbedClient(RequestLog()) { path in
            path.hasSuffix("/confirm") ? (200, confirmed) : (200, codeSent)
        }
        let (manager, stored) = manager(client, key: key)

        await manager.sendSignInCode(email: "new@example.com")
        await manager.signIn(email: "new@example.com", code: "87654321")

        #expect(stored() == ["trial-token"])
        guard case .trial = manager.status else {
            Issue.record("expected a trial, got \(manager.status)")
            return
        }
    }

    /// A server that sends no terms leaves nothing of an earlier answer.
    @Test func theCodeStepKnowsTheTermsOfATrialWhenTheServerSendsThem() async {
        let log = RequestLog()
        let client = stubbedClient(log) { path in
            log.count(path) == 1
                ? (200, #"{"status":"code_sent","expires_in_seconds":900,"trial_days":21,"trial_unlocks":false}"#)
                : (200, codeSent)
        }
        let (manager, _) = manager(client, key: Curve25519.Signing.PrivateKey())
        #expect(manager.signInCodeResponse == nil)

        await manager.sendSignInCode(email: "new@example.com")
        #expect(manager.signInCodeResponse?.trialDays == 21)
        #expect(manager.signInCodeResponse?.trialUnlocks == false)

        await manager.sendSignInCode(email: "new@example.com")
        #expect(manager.signInStep == .code(email: "new@example.com"))
        #expect(manager.signInCodeResponse?.trialDays == nil)
        #expect(manager.signInCodeResponse?.trialUnlocks == nil)
    }

    /// The sign-in routes send the stable code as `error` only. Each one
    /// must reach `lastError` as itself, which the sheet maps to its text,
    /// not collapse into "could not reach the license server".
    @Test func codeErrorsAreShownByCode() async {
        let confirmCodes = [
            "code_invalid", "code_locked", "account_unavailable", "mail_unavailable",
            "rate_limited", "invalid_email", "device_required", "store_error",
        ]
        for code in confirmCodes {
            let client = stubbedClient(RequestLog()) { path in
                path.hasSuffix("/confirm")
                    ? (code == "rate_limited" ? 429 : 400, #"{"error":"\#(code)","message":"refused"}"#)
                    : (200, codeSent)
            }
            let (manager, stored) = manager(client, key: Curve25519.Signing.PrivateKey())
            await manager.sendSignInCode(email: "owner@example.com")

            await manager.signIn(email: "owner@example.com", code: "12345678")

            #expect(manager.lastError == code)
            // A wrong code leaves the code field up for another try.
            #expect(manager.signInStep == .code(email: "owner@example.com"))
            #expect(stored().isEmpty)
        }

        for (status, code) in [(400, "invalid_email"), (429, "rate_limited"), (503, "mail_unavailable")] {
            let client = stubbedClient(RequestLog()) { _ in (status, #"{"error":"\#(code)","message":"refused"}"#) }
            let (manager, _) = manager(client, key: Curve25519.Signing.PrivateKey())

            await manager.sendSignInCode(email: "owner@example.com")

            #expect(manager.lastError == code)
            #expect(manager.signInStep == .email)
        }
    }

    /// The AI panel's "Sign In…" button mails a code to the account's
    /// address and moves the sheet to the code step. Pressing it again while
    /// that code is live sends nothing; once the server's lifetime for it
    /// has passed, it sends a new one.
    @Test func signInRequiredSwitchesToCodeStep() async {
        let log = RequestLog()
        let (manager, _) = manager(stubbedClient(log) { _ in (200, codeSent) }, key: Curve25519.Signing.PrivateKey())
        let sentAt = Date(timeIntervalSince1970: 1_800_000_000)

        await manager.requireSignIn(email: "owner@example.com", now: sentAt)

        #expect(log.paths == ["/v1/account/signin/code"])
        #expect(log.requests.last?.body["email"] == "owner@example.com")
        #expect(manager.signInStep == .code(email: "owner@example.com"))
        #expect(manager.signInRequired)
        #expect(manager.lastError == nil)

        await manager.requireSignIn(email: "owner@example.com", now: sentAt.addingTimeInterval(899))
        #expect(log.paths.count == 1)

        await manager.requireSignIn(email: "owner@example.com", now: sentAt.addingTimeInterval(900))
        #expect(log.paths.count == 2)
    }

    /// Refusals met by background work only mark the sheet: the email step
    /// comes up with the address filled in, and nothing is mailed.
    @Test func backgroundSignInRequiredSendsNoCode() async {
        let log = RequestLog()
        let (manager, _) = manager(stubbedClient(log) { _ in (200, codeSent) }, key: Curve25519.Signing.PrivateKey())

        manager.markSignInRequired(email: " owner@example.com ")

        #expect(log.paths.isEmpty)
        #expect(manager.signInRequired)
        #expect(manager.signInStep == .email)
        #expect(manager.signInEmailSuggestion == "owner@example.com")
    }

    /// A live code step survives a later refusal for the same address, so
    /// the code already in the inbox can still be entered.
    @Test func aRefusalKeepsALiveCodeStep() async {
        let (manager, _) = manager(stubbedClient(RequestLog()) { _ in (200, codeSent) }, key: Curve25519.Signing.PrivateKey())
        let sentAt = Date(timeIntervalSince1970: 1_800_000_000)
        await manager.sendSignInCode(email: "owner@example.com", now: sentAt)

        manager.markSignInRequired(email: "owner@example.com", now: sentAt.addingTimeInterval(60))
        #expect(manager.signInStep == .code(email: "owner@example.com"))

        manager.markSignInRequired(email: "owner@example.com", now: sentAt.addingTimeInterval(901))
        #expect(manager.signInStep == .email)
    }

    /// Top-up answers 403 `signin_required` for a signed-in but unconfirmed
    /// device. The refusal prefills the account's address and mails nothing.
    @Test func aRefusedTopupAsksForSignIn() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let confirmed = try activation(key, plan: "trial", token: "trial-token")
        let log = RequestLog()
        let client = stubbedClient(log) { path in
            switch path {
            case "/v1/ai/topup": (403, #"{"error":"signin_required","message":"Sign in first."}"#)
            case "/v1/account/signin/confirm": (200, confirmed)
            default: (200, codeSent)
            }
        }
        let (manager, _) = manager(client, key: key)
        await manager.sendSignInCode(email: "owner@example.com")
        await manager.signIn(email: "owner@example.com", code: "12345678")
        #expect(manager.payload?.email == "owner@example.com")

        let url = await manager.startTopup(amountCents: 499, token: "trial-token")

        #expect(url == nil)
        #expect(log.paths.last == "/v1/ai/topup")
        #expect(log.paths.filter { $0 == "/v1/account/signin/code" }.count == 1)
        #expect(manager.signInRequired)
        #expect(manager.signInStep == .email)
        #expect(manager.signInEmailSuggestion == "owner@example.com")
    }

    @Test func signInRequiredWithoutAnEmailAsksForOne() async {
        let log = RequestLog()
        let (manager, _) = manager(stubbedClient(log) { _ in (200, codeSent) }, key: Curve25519.Signing.PrivateKey())

        await manager.requireSignIn(email: nil)

        #expect(log.paths.isEmpty)
        #expect(manager.signInRequired)
        #expect(manager.signInStep == .email)
    }

    /// The App Store routes answer 403 `signin_required`; the purchase is
    /// kept unfinished and the sheet shows the sign-in prompt.
    @Test func appStoreSignInRequiredKeepsThePurchase() {
        let outcome = AppStoreRedeemOutcome.from(.failure(APIError(code: "signin_required", message: "")))
        #expect(outcome == .keep(.signInRequired))
        #expect(!outcome.finishesTransaction)
    }

    @Test func missingVerifiedFieldIsTreatedAsVerified() async throws {
        let older = try JSONDecoder().decode(AICreditBalance.self, from: Data(#"{"balance_micros":0}"#.utf8))
        #expect(older.verified)

        let unverified = try JSONDecoder().decode(
            AICreditBalance.self, from: Data(#"{"balance_micros":0,"verified":false}"#.utf8)
        )
        #expect(!unverified.verified)

        let client = stubbedClient(RequestLog()) { _ in (200, #"{"plan":"topup","balance_micros":2500000}"#) }
        let balance = try await client.aiBalance(token: "t")
        #expect(balance == AICreditBalance(balanceMicros: 2_500_000, paidCreditMicros: nil, verified: true))
    }

    /// A token can be left without a license, and then nothing else that the
    /// sheet shows changes on Sign Out.
    @Test func signingOutWithoutALicenseIsShown() {
        let (manager, _) = manager(stubbedClient(RequestLog()) { _ in (500, "{}") }, key: .init())
        #expect(manager.payload == nil)
        let told = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = manager.canSignOut(hasStoredToken: true) } onChange: { told.withLock { $0 = true } }
        manager.forgetLicense()
        #expect(told.withLock { $0 })
        #expect(!manager.canSignOut(hasStoredToken: false))
    }
}
