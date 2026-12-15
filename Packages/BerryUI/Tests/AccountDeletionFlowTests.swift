import BerryLicense
import Foundation
import Testing

@testable import BerryUI

/// In-process HTTP stub for `LicenseClient`, keyed by host so each test owns
/// its answers. A private copy, like the other test files' stubs.
private final class DeletionStubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, Data?) -> (Int, String)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]

    static func session(host: String, handler: @escaping Handler) -> URLSession {
        lock.withLock { handlers[host] = handler }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DeletionStubURLProtocol.self]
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

private let codeSent = (200, #"{"status":"code_sent","expires_in_seconds":900}"#)
private let pendingDeletion = (200, #"{"status":"pending_deletion","requested_at":1797408000,"purge_after":1800000000}"#)
private let pendingBody = #"{"error":"account_pending_deletion","code":"account_pending_deletion","message":"This account is scheduled for deletion.","purge_at":1800000000}"#

/// What the flow did through its injected closures.
@MainActor
private final class Effects {
    var markedPurgeDates: [Date] = []
    var resyncs = 0
}

@MainActor
@Suite("Account deletion flow")
struct AccountDeletionFlowTests {
    private func makeFlow(
        _ mode: AccountDeletionFlow.Mode,
        email: String = "",
        token: String? = "stored-token",
        log: RequestLog = RequestLog(),
        effects: Effects = Effects(),
        signedInAfterResync: Bool = true,
        answer: @escaping @Sendable (String) -> (Int, String)
    ) -> AccountDeletionFlow {
        let host = "deletion-\(UUID().uuidString.lowercased()).invalid"
        let session = DeletionStubURLProtocol.session(host: host) { request, body in
            log.record(request, body)
            return answer(request.url?.path ?? "")
        }
        return AccountDeletionFlow(
            mode: mode,
            email: email,
            client: LicenseClient(baseURL: URL(string: "https://\(host)")!, session: session),
            token: { token },
            markPending: { effects.markedPurgeDates.append($0) },
            resync: { effects.resyncs += 1 },
            isSignedIn: { signedInAfterResync }
        )
    }

    /// The token is kept for the cancel, so confirming only records the
    /// pending state; nothing signs this Mac out.
    @Test func deletingSendsTheStoredTokenThenMarksThePurgeDate() async {
        let log = RequestLog()
        let effects = Effects()
        let flow = makeFlow(.delete, log: log, effects: effects) { path in
            path.hasSuffix("/confirm") ? pendingDeletion : codeSent
        }

        await flow.requestCode()
        #expect(flow.phase == .codeSent)
        #expect(effects.markedPurgeDates.isEmpty)
        flow.code = "123 456"
        await flow.confirm()

        #expect(flow.phase == .deleted(purgeAt: Date(timeIntervalSince1970: 1_800_000_000)))
        #expect(effects.markedPurgeDates == [Date(timeIntervalSince1970: 1_800_000_000)])
        #expect(flow.errorMessage == nil)
        let requests = log.requests
        #expect(requests.map(\.path) == ["/v1/account/deletion/code", "/v1/account/deletion/confirm"])
        #expect(requests.map(\.authorization) == ["Bearer stored-token", "Bearer stored-token"])
        #expect(requests[1].body == ["code": "123456"])
    }

    @Test func confirmWaitsForAllSixDigits() async {
        let log = RequestLog()
        let flow = makeFlow(.delete, log: log) { _ in codeSent }
        await flow.requestCode()
        flow.code = "12345"

        #expect(!flow.canConfirm)
        await flow.confirm()
        #expect(log.requests.count == 1)
    }

    @Test func withoutAStoredTokenNothingIsSent() async {
        let log = RequestLog()
        let flow = makeFlow(.delete, token: nil, log: log) { _ in codeSent }

        await flow.requestCode()

        #expect(log.requests.isEmpty)
        #expect(flow.phase == .start)
        #expect(flow.errorMessage == L("Sign in again to delete this account."))
    }

    @Test(arguments: [
        ("invalid_code", "The code is not correct. Check the latest email and try again, or send a new code."),
        ("code_expired", "The code has expired. Send a new code."),
        ("too_many_attempts", "Too many wrong codes. Try again later."),
    ])
    func aRejectedCodeShowsItsMessageAndKeepsTheAccount(code: String, message: String) async {
        let effects = Effects()
        let flow = makeFlow(.delete, effects: effects) { path in
            path.hasSuffix("/confirm") ? (400, #"{"code":"\#(code)","message":"server text"}"#) : codeSent
        }
        await flow.requestCode()
        flow.code = "000000"

        await flow.confirm()

        #expect(flow.errorMessage == L(String.LocalizationValue(message)))
        #expect(flow.phase == .codeSent)
        #expect(effects.markedPurgeDates.isEmpty)
    }

    @Test(arguments: [
        (429, "rate_limited", "Too many codes were requested. Try again later."),
        (503, "mail_off", "Codes cannot be emailed right now. Try again later."),
        (502, "mail_failed", "The code email could not be sent. Try again in a few minutes."),
        (500, "store_error", "The request failed. Try again later."),
    ])
    func aRefusedCodeRequestShowsItsMessage(status: Int, code: String, message: String) async {
        let flow = makeFlow(.delete) { _ in (status, #"{"code":"\#(code)","message":"server text"}"#) }

        await flow.requestCode()

        #expect(flow.errorMessage == L(String.LocalizationValue(message)))
        #expect(flow.phase == .start)
    }

    @Test func anUnreadableAnswerShowsTheGenericMessage() async {
        let flow = makeFlow(.delete) { _ in (500, "not json") }

        await flow.requestCode()

        #expect(flow.errorMessage == licenseErrorMessage("badResponse"))
    }

    @Test func anAccountAlreadyPendingShowsItsPurgeDate() async {
        let effects = Effects()
        let flow = makeFlow(.delete, effects: effects) { _ in (401, pendingBody) }

        await flow.requestCode()

        let purgeAt = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(flow.errorMessage == L("This account is already scheduled for deletion on \(accountDeletionDateText(purgeAt))."))
        #expect(effects.markedPurgeDates.isEmpty)
    }

    @Test func cancellingSendsTheEmailWithoutATokenThenResyncs() async {
        let log = RequestLog()
        let effects = Effects()
        let flow = makeFlow(.cancel, email: " owner@example.com\n", log: log, effects: effects) { path in
            path.hasSuffix("/confirm")
                ? (200, #"{"status":"restored"}"#)
                : (200, #"{"status":"code_sent_if_pending","message":"sent if pending"}"#)
        }

        await flow.requestCode()
        flow.code = "654321"
        await flow.confirm()

        #expect(flow.phase == .restored(signedIn: true))
        #expect(effects.resyncs == 1)
        #expect(effects.markedPurgeDates.isEmpty)
        let requests = log.requests
        #expect(requests.map(\.path) == ["/v1/account/deletion/cancel/code", "/v1/account/deletion/cancel/confirm"])
        #expect(requests.allSatisfy { $0.authorization == nil })
        #expect(requests[0].body == ["email": "owner@example.com"])
        #expect(requests[1].body == ["email": "owner@example.com", "code": "654321"])
    }

    /// The device lookup only restores an account with a license key, so a
    /// trial or top-up account can come back signed out.
    @Test func aCancelThatLeavesThisMacSignedOutSaysToSignInAgain() async {
        let flow = makeFlow(.cancel, email: "owner@example.com", signedInAfterResync: false) { path in
            path.hasSuffix("/confirm")
                ? (200, #"{"status":"restored"}"#)
                : (200, #"{"status":"code_sent_if_pending","message":"sent if pending"}"#)
        }
        await flow.requestCode()
        flow.code = "654321"

        await flow.confirm()

        #expect(flow.phase == .restored(signedIn: false))
    }

    @Test func changeEmailReturnsToTheEmailField() async {
        let flow = makeFlow(.cancel, email: "wrong@example.com") { _ in
            (200, #"{"status":"code_sent_if_pending","message":"sent if pending"}"#)
        }
        await flow.requestCode()
        flow.code = "12"

        flow.changeEmail()

        #expect(flow.phase == .start)
        #expect(flow.code.isEmpty)
    }

    /// A second tap while the first request is in flight sends nothing.
    @Test func aSecondSubmissionWhileWorkingIsIgnored() async {
        let log = RequestLog()
        let flow = makeFlow(.delete, log: log) { _ in codeSent }

        async let first: Void = flow.requestCode()
        async let second: Void = flow.requestCode()
        _ = await (first, second)

        #expect(log.requests.count == 1)
        #expect(flow.phase == .codeSent)
    }

    /// The cancel lockouts can be caused by a stranger, so they name support.
    /// `rate_limited` on the confirm counts attempts, not code requests.
    @Test(arguments: [
        ("too_many_attempts", true, "Too many wrong codes. Try again later, or contact support at info@berryhub.app."),
        ("rate_limited", true, "Too many attempts. Try again later, or contact support at info@berryhub.app."),
        ("rate_limited", false, "Too many codes were requested. Try again later, or contact support at info@berryhub.app."),
    ])
    func aCancelLockoutNamesSupport(code: String, onConfirm: Bool, message: String) async {
        let flow = makeFlow(.cancel, email: "owner@example.com") { path in
            let refused = (429, #"{"code":"\#(code)","message":"server text"}"#)
            if path.hasSuffix("/confirm") { return refused }
            return onConfirm ? (200, #"{"status":"code_sent_if_pending","message":"sent if pending"}"#) : refused
        }
        await flow.requestCode()
        if onConfirm {
            flow.code = "654321"
            await flow.confirm()
        }

        #expect(flow.errorMessage == L(String.LocalizationValue(message)))
    }

    /// While a cancel code is live the server sends no new one, so Resend
    /// waits out the code's 15 minutes.
    @Test func resendingACancelCodeWaitsForTheCodeToExpire() async {
        let log = RequestLog()
        let flow = makeFlow(.cancel, email: "owner@example.com", log: log) { _ in
            (200, #"{"status":"code_sent_if_pending","message":"sent if pending"}"#)
        }
        let sentAt = Date(timeIntervalSince1970: 1_800_000_000)

        await flow.requestCode(now: sentAt)
        #expect(!flow.canResend(now: sentAt.addingTimeInterval(14 * 60)))
        await flow.requestCode(now: sentAt.addingTimeInterval(14 * 60))
        #expect(log.requests.count == 1)

        #expect(flow.canResend(now: sentAt.addingTimeInterval(15 * 60)))
        await flow.requestCode(now: sentAt.addingTimeInterval(15 * 60))
        #expect(log.requests.count == 2)
    }

    /// The server limits live cancel codes per email, so a changed address
    /// can request one at once.
    @Test func changingTheEmailAllowsANewCancelCodeAtOnce() async {
        let log = RequestLog()
        let flow = makeFlow(.cancel, email: "a@example.com", log: log) { _ in
            (200, #"{"status":"code_sent_if_pending","message":"sent if pending"}"#)
        }
        let sentAt = Date(timeIntervalSince1970: 1_800_000_000)
        await flow.requestCode(now: sentAt)

        flow.changeEmail()
        flow.email = "b@example.com"
        await flow.requestCode(now: sentAt.addingTimeInterval(60))

        #expect(log.requests.map { $0.body["email"] } == ["a@example.com", "b@example.com"])
        #expect(flow.phase == .codeSent)
    }

    @Test func aDeletionCodeCanBeResentAtOnce() async {
        let flow = makeFlow(.delete) { _ in codeSent }
        await flow.requestCode()
        #expect(flow.canResend())
    }

    @Test func aFailedCancelNamesEveryCauseAndDoesNotResync() async {
        let effects = Effects()
        let flow = makeFlow(.cancel, email: "owner@example.com", effects: effects) { path in
            path.hasSuffix("/confirm")
                ? (400, #"{"code":"invalid_code","message":"server text"}"#)
                : (200, #"{"status":"code_sent_if_pending","message":"sent if pending"}"#)
        }
        await flow.requestCode()
        flow.code = "654321"

        await flow.confirm()

        #expect(flow.errorMessage == L("The code is not valid. It may be wrong or expired, or no deletion is pending for this email."))
        #expect(effects.resyncs == 0)
    }

    @Test func aCancelNeedsAnEmail() {
        let flow = makeFlow(.cancel) { _ in codeSent }
        #expect(!flow.canRequestCode)
        flow.email = "owner@example.com"
        #expect(flow.canRequestCode)
    }
}

@Suite("Account deletion strings")
struct AccountDeletionStringsTests {
    private func localized(_ key: String, in language: String) -> String? {
        guard let path = berryModuleBundle.path(forResource: language, ofType: "lproj"),
              let bundle = Bundle(path: path)
        else { return nil }
        let missing = "\u{0}missing"
        let value = bundle.localizedString(forKey: key, value: missing, table: nil)
        return value == missing ? nil : value
    }

    private static let keys = [
        "Delete Account…", "Cancel a Pending Deletion…", "Cancel Deletion…",
        "This account is scheduled for deletion on %@.", "This account is scheduled for deletion.",
        "This account is not available. If a deletion is pending for this account, it can be cancelled below.",
        "Delete Account", "Cancel Account Deletion", "Cancel Deletion", "Send Code", "Resend Code", "6-digit code",
        "Deleting the account:",
        "Access stops immediately on every device.",
        "Account data is deleted after 30 days.",
        "Payment records are kept, without the email address.",
        "Any remaining AI credit is lost when the account data is deleted.",
        "The deletion is cancelled. Sign in again on this Mac with the license key or the trial email.",
        "Change Email", "Sending request",
        "Until the deletion date, the deletion can be cancelled from the License window with the account's email address.",
        "Until the deletion date, the deletion can be cancelled from the BerryDB Account window with the account's email address.",
        "The deletion is cancelled. Sign in again on this Mac with the account's email address.",
        "The account data will be deleted on %@. Until then, the deletion can be cancelled from the BerryDB Account window with the account's email address.",
        "A confirmation code is sent to the account's email address.",
        "Enter the code from the email.",
        "Enter the email address of the account. If a deletion is pending for it, a code is sent there.",
        "If a deletion is pending for this email, a code has been sent to it. Enter the code.",
        "The account is scheduled for deletion, and access has stopped on every device, this Mac included.",
        "A new code can be sent only after this one expires, 15 minutes after it was sent.",
        "Too many wrong codes. Try again later, or contact support at info@berryhub.app.",
        "Too many attempts. Try again later, or contact support at info@berryhub.app.",
        "Too many codes were requested. Try again later, or contact support at info@berryhub.app.",
        "The account data will be deleted on %@. Until then, the deletion can be cancelled from the License window with the account's email address.",
        "The deletion is cancelled and the account is kept.",
        "The code is not correct. Check the latest email and try again, or send a new code.",
        "The code is not valid. It may be wrong or expired, or no deletion is pending for this email.",
        "The code has expired. Send a new code.",
        "Too many wrong codes. Try again later.",
        "Too many codes were requested. Try again later.",
        "Codes cannot be emailed right now. Try again later.",
        "The code email could not be sent. Try again in a few minutes.",
        "Enter a valid email address.",
        "This account has no email address, so it cannot be deleted from the app.",
        "This account is already scheduled for deletion on %@.",
        "This account is already scheduled for deletion.",
        "Sign in again to delete this account.",
        "The request failed. Try again later.",
    ]

    @Test func everyStringIsTranslatedForEveryShippedLanguage() throws {
        for key in Self.keys {
            #expect(localized(key, in: "en") == key)
            let vietnamese = try #require(localized(key, in: "vi"), "vi.lproj has no entry for \(key)")
            #expect(vietnamese != key)
            #expect(vietnamese.contains("%@") == key.contains("%@"))
        }
    }

    /// Add Credit is hidden while a deletion is pending, so the top-up
    /// status card stops pointing to it.
    @MainActor
    @Test func theTopupCardDropsTheTopUpHintWhileADeletionIsPending() {
        #expect(LicenseView.topupStatusDetail(pendingDeletion: true) == L("Pay-as-you-go AI credit."))
        #expect(LicenseView.topupStatusDetail(pendingDeletion: false) == L("Pay-as-you-go — top up any time below."))
        #expect(localized("Pay-as-you-go AI credit.", in: "vi") == "Số dư AI trả theo mức dùng.")
    }

    @Test func thePendingCodesNeverShowRaw() {
        #expect(licenseErrorMessage("account_pending_deletion") == L("This account is scheduled for deletion."))
        #expect(licenseErrorMessage("account_unavailable") == L("This account is not available. If a deletion is pending for this account, it can be cancelled below."))
    }
}
