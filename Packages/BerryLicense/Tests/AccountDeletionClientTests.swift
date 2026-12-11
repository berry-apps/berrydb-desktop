import CryptoKit
import Foundation
import Testing

@testable import BerryLicense

/// In-process HTTP stub for `LicenseClient`, keyed by host so each test owns
/// its answers. A private copy, like the other test targets' stubs.
private final class LicenseStubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, Data?) -> (Int, String)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]

    static func session(host: String, handler: @escaping Handler) -> URLSession {
        lock.withLock { handlers[host] = handler }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LicenseStubURLProtocol.self]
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

/// One request as the stub saw it.
private struct SeenRequest: Sendable {
    let path: String
    let authorization: String?
    let body: [String: String]
}

private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [SeenRequest] = []
    var requests: [SeenRequest] { lock.withLock { _requests } }

    func record(_ request: URLRequest, _ body: Data?) {
        let decoded = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] } ?? [:]
        let seen = SeenRequest(
            path: request.url?.path ?? "",
            authorization: request.value(forHTTPHeaderField: "Authorization"),
            body: decoded
        )
        lock.withLock { _requests.append(seen) }
    }
}

private let pendingBody = #"{"error":"account_pending_deletion","code":"account_pending_deletion","message":"This account is scheduled for deletion.","purge_at":1800000000}"#

/// A client whose every request is answered by `answer` and recorded.
private func stubbedClient(
    _ log: RequestLog, answer: @escaping @Sendable (String) -> (Int, String)
) -> LicenseClient {
    let host = "license-\(UUID().uuidString.lowercased()).invalid"
    let session = LicenseStubURLProtocol.session(host: host) { request, body in
        log.record(request, body)
        return answer(request.url?.path ?? "")
    }
    return LicenseClient(baseURL: URL(string: "https://\(host)")!, session: session)
}

@Suite("Account deletion: license client")
struct AccountDeletionClientTests {
    @Test func deletionRoutesCarryTheStoredBearerToken() async throws {
        let log = RequestLog()
        let client = stubbedClient(log) { path in
            path.hasSuffix("/confirm")
                ? (200, #"{"status":"pending_deletion","requested_at":1797408000,"purge_after":1800000000}"#)
                : (200, #"{"status":"code_sent","expires_in_seconds":900}"#)
        }

        let sent = try await client.requestDeletionCode(token: "stored-token")
        let confirmed = try await client.confirmDeletion(code: "123456", token: "stored-token")

        #expect(sent.status == "code_sent")
        #expect(confirmed.purgeDate == Date(timeIntervalSince1970: 1_800_000_000))
        let requests = log.requests
        #expect(requests.map(\.path) == ["/v1/account/deletion/code", "/v1/account/deletion/confirm"])
        #expect(requests.map(\.authorization) == ["Bearer stored-token", "Bearer stored-token"])
        #expect(requests[1].body == ["code": "123456"])
    }

    @Test func cancelRoutesSendTheEmailWithoutAToken() async throws {
        let log = RequestLog()
        let client = stubbedClient(log) { path in
            path.hasSuffix("/confirm")
                ? (200, #"{"status":"restored"}"#)
                : (200, #"{"status":"code_sent_if_pending","message":"If a deletion is pending for this email, a code has been sent to it."}"#)
        }

        _ = try await client.requestCancelDeletionCode(email: "owner@example.com")
        let restored = try await client.confirmCancelDeletion(email: "owner@example.com", code: "654321")

        #expect(restored.status == "restored")
        let requests = log.requests
        #expect(requests.map(\.path) == ["/v1/account/deletion/cancel/code", "/v1/account/deletion/cancel/confirm"])
        #expect(requests.allSatisfy { $0.authorization == nil })
        #expect(requests[0].body == ["email": "owner@example.com"])
        #expect(requests[1].body == ["email": "owner@example.com", "code": "654321"])
    }

    @Test func thePendingDeletionBodyDecodesWithItsPurgeDate() async {
        let client = stubbedClient(RequestLog()) { _ in (401, pendingBody) }

        await #expect(throws: APIError(code: "account_pending_deletion", message: "This account is scheduled for deletion.", purgeAt: 1_800_000_000)) {
            try await client.requestDeletionCode(token: "stored-token")
        }
    }

    @Test func anErrorWithoutAPurgeDateStillDecodes() async {
        let client = stubbedClient(RequestLog()) { _ in (400, #"{"code":"invalid_code","message":"wrong"}"#) }

        await #expect(throws: APIError(code: "invalid_code", message: "wrong")) {
            try await client.confirmDeletion(code: "000000", token: "stored-token")
        }
    }
}

@MainActor
@Suite("Account deletion: pending answer in the license manager")
struct PendingDeletionLicenseManagerTests {
    @Test func aPendingDeletionIsNotADefinitiveRejection() {
        #expect(!LicenseManager.isDefinitiveRejection(APIError(code: "account_pending_deletion", message: "", purgeAt: 1)))
    }

    /// A refresh answered with the pending body records the purge date and
    /// keeps the token: a cancelled deletion makes the same token valid again.
    @Test func aRefreshAnsweredPendingRecordsTheDateAndKeepsTheToken() async {
        let manager = LicenseManager(client: stubbedClient(RequestLog()) { _ in (401, pendingBody) })
        var cleared = false
        manager.clearOnRejection = { cleared = true }

        await manager.refresh(token: "stored-token")

        #expect(manager.pendingDeletion == PendingDeletion(purgeAt: Date(timeIntervalSince1970: 1_800_000_000)))
        #expect(!cleared)
    }

    /// The same path still clears on `plan_required`, so the test above
    /// proves the pending body is kept apart rather than that nothing clears.
    @Test func aRefreshAnsweredPlanRequiredStillClears() async {
        let manager = LicenseManager(client: stubbedClient(RequestLog()) { _ in
            (401, #"{"code":"plan_required","message":"sign in"}"#)
        })
        var cleared = false
        manager.clearOnRejection = { cleared = true }

        await manager.refresh(token: "stored-token")

        #expect(cleared)
        #expect(manager.pendingDeletion == nil)
    }

    private func idleManager() -> LicenseManager {
        LicenseManager(client: LicenseClient(baseURL: URL(string: "https://example.invalid")!))
    }

    private static let pending = PendingDeletion(purgeAt: Date(timeIntervalSince1970: 1_800_000_000))

    @Test func aPendingAnswerFromOutsideIsRecorded() {
        let manager = idleManager()
        manager.noteAccountState(Self.pending, answeredFor: "stored-token", storedToken: "stored-token")
        #expect(manager.pendingDeletion == Self.pending)
    }

    /// A deletion cancelled on another Mac restores this token without any
    /// call through this manager; the next successful poll is the signal.
    @Test func aSuccessForTheStoredTokenClearsThePendingState() {
        let manager = idleManager()
        manager.noteAccountState(Self.pending, answeredFor: "stored-token", storedToken: "stored-token")
        manager.noteAccountState(nil, answeredFor: "stored-token", storedToken: "stored-token")
        #expect(manager.pendingDeletion == nil)
    }

    @Test func aSuccessForAnotherTokenKeepsThePendingState() {
        let manager = idleManager()
        manager.noteAccountState(Self.pending, answeredFor: "stored-token", storedToken: "stored-token")
        manager.noteAccountState(nil, answeredFor: "dev-token", storedToken: "stored-token")
        #expect(manager.pendingDeletion == Self.pending)
    }

    // MARK: - The suspended token survives a deletion and works after a cancel

    private static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// A blob for this device signed with `key`, as the refresh route returns it.
    private static func signedTopupBlob(_ key: Curve25519.Signing.PrivateKey) throws -> String {
        let json = Data(#"{"plan":"topup","email":"owner@example.com","device_hash":"\#(DeviceID.deviceHash())","exp":2100000000,"issued_at":0,"fallback_ver":"1.0"}"#.utf8)
        return base64url(json) + "." + base64url(try key.signature(for: json))
    }

    /// Confirming a deletion records the purge date without touching the
    /// token, and after a cancel the same token refreshes the license: the
    /// only way back for a top-up account, whose credit the device lookup
    /// cannot find.
    @Test func afterACancelTheKeptTokenRefreshesTheLicense() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let blob = try Self.signedTopupBlob(key)
        let log = RequestLog()
        let client = stubbedClient(log) { _ in
            (200, #"{"license":"\#(blob)","api_token":"stored-token","plan":"topup","exp":2100000000}"#)
        }
        let manager = LicenseManager(client: client, publicKeyBase64: key.publicKey.rawRepresentation.base64EncodedString())
        var persistedTokens: [String] = []
        manager.persistInstalled = { _, token in persistedTokens.append(token) }
        var cleared = false
        manager.clearOnRejection = { cleared = true }

        manager.markPendingDeletion(purgeAt: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(manager.pendingDeletion?.purgeAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(log.requests.isEmpty)

        await manager.resyncAfterRestoredAccount(storedToken: "stored-token")

        #expect(log.requests.map(\.path) == ["/v1/licenses/refresh"])
        #expect(log.requests.map(\.authorization) == ["Bearer stored-token"])
        #expect(manager.pendingDeletion == nil)
        #expect(persistedTokens == ["stored-token"])
        #expect(!cleared)
        guard case .active(plan: "topup", _) = manager.status else {
            Issue.record("expected an active top-up license, got \(manager.status)")
            return
        }
    }

    @Test func withoutAStoredTokenTheResyncFallsBackToTheDeviceLookup() async {
        let log = RequestLog()
        let manager = LicenseManager(client: stubbedClient(log) { _ in
            (404, #"{"code":"no_subscription","message":"none"}"#)
        })
        manager.markPendingDeletion(purgeAt: Date(timeIntervalSince1970: 1_800_000_000))

        await manager.resyncAfterRestoredAccount(storedToken: nil)

        #expect(log.requests.map(\.path) == ["/v1/licenses/by-device"])
        #expect(manager.pendingDeletion == nil)
    }

    /// The AI transport re-syncs through the device lookup on a 401, which
    /// answers 409 `account_unavailable` while the deletion is pending.
    @Test func theDeviceLookupDuringAPendingDeletionClearsNothing() async {
        let manager = LicenseManager(client: stubbedClient(RequestLog()) { _ in
            (409, #"{"error":"account_unavailable","code":"account_unavailable","message":"This account is not available."}"#)
        })
        var cleared = false
        manager.clearOnRejection = { cleared = true }
        manager.markPendingDeletion(purgeAt: Date(timeIntervalSince1970: 1_800_000_000))

        await manager.syncFromBackend()

        #expect(!cleared)
        #expect(manager.pendingDeletion?.purgeAt == Date(timeIntervalSince1970: 1_800_000_000))
    }

    @Test func anActivationAnsweredPendingRecordsTheDateAndClearsNothing() async {
        let manager = LicenseManager(client: stubbedClient(RequestLog()) { _ in (409, pendingBody) })
        var cleared = false
        manager.clearOnRejection = { cleared = true }

        await manager.activate(key: "KEY")

        #expect(manager.pendingDeletion?.purgeAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(manager.lastError == "account_pending_deletion")
        #expect(!cleared)
    }
}

