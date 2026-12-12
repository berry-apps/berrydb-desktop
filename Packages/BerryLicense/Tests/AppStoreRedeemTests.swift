import Foundation
import Testing

@testable import BerryLicense

/// In-process HTTP stub for `LicenseClient`, keyed by host so each test owns
/// its answers. Shared by the App Store suites in this target.
final class AppStoreStubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, Data?) -> (Int, String)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]

    static func session(host: String, handler: @escaping Handler) -> URLSession {
        lock.withLock { handlers[host] = handler }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppStoreStubURLProtocol.self]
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
        // Status 0 stands for a request that never reaches the server.
        guard status != 0 else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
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
struct AppStoreSeenRequest: Sendable {
    let method: String
    let path: String
    let authorization: String?
    let body: [String: String]
}

final class AppStoreRequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [AppStoreSeenRequest] = []
    var requests: [AppStoreSeenRequest] { lock.withLock { _requests } }

    func record(_ request: URLRequest, _ body: Data?) {
        let decoded = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] } ?? [:]
        let seen = AppStoreSeenRequest(
            method: request.httpMethod ?? "",
            path: request.url?.path ?? "",
            authorization: request.value(forHTTPHeaderField: "Authorization"),
            body: decoded
        )
        lock.withLock { _requests.append(seen) }
    }
}

/// A client whose every request is answered by `answer` and recorded.
func appStoreStubbedClient(
    _ log: AppStoreRequestLog, answer: @escaping @Sendable (String) -> (Int, String)
) -> LicenseClient {
    let host = "appstore-\(UUID().uuidString.lowercased()).invalid"
    let session = AppStoreStubURLProtocol.session(host: host) { request, body in
        log.record(request, body)
        return answer(request.url?.path ?? "")
    }
    return LicenseClient(baseURL: URL(string: "https://\(host)")!, session: session)
}

@Suite("App Store redeem: server calls and settle decision")
struct AppStoreRedeemTests {
    /// One server answer and the outcome it must settle to.
    struct Case: Sendable, CustomTestStringConvertible {
        let answer: Result<AppStoreRedeemResponse, any Error>
        let expected: AppStoreRedeemOutcome
        let testDescription: String

        static func ok(_ status: String, _ expected: AppStoreRedeemOutcome) -> Case {
            Case(answer: .success(AppStoreRedeemResponse(status: status, balanceMicros: 1)),
                 expected: expected, testDescription: "200 \(status)")
        }

        static func error(_ code: String, _ expected: AppStoreRedeemOutcome) -> Case {
            Case(answer: .failure(APIError(code: code, message: code)), expected: expected, testDescription: code)
        }

        static func client(_ error: LicenseClientError, _ expected: AppStoreRedeemOutcome) -> Case {
            Case(answer: .failure(error), expected: expected, testDescription: "\(error)")
        }
    }

    static let cases: [Case] = [
        .ok("credited", .credited(capped: false)),
        .ok("capped", .credited(capped: true)),
        .ok("duplicate", .alreadyCredited),
        .error("refunded", .keep(.refunded)),
        .error("transaction_revoked", .discard(.refunded)),
        .error("not_consumable", .keep(.notCreditable)),
        .error("invalid_environment", .keep(.notCreditable)),
        .error("plan_required", .keep(.signInRequired)),
        .error("email_required", .keep(.emailRequired)),
        .error("account_token_mismatch", .keep(.otherAccount)),
        .error("account_token_missing", .keep(.otherAccount)),
        .error("held", .keep(.held)),
        .error("unknown_product", .keep(.held)),
        .error("account_pending_deletion", .keep(.pendingDeletion)),
        .error("invalid_transaction", .keep(.temporary)),
        .error("retry", .keep(.temporary)),
        .error("appstore_off", .keep(.temporary)),
        .error("credit_failed", .keep(.temporary)),
        .client(.transport, .keep(.temporary)),
        .client(.badResponse, .keep(.temporary)),
        .error("something_new", .keep(.temporary)),
        // A 200 with a status this client does not know claims nothing.
        .ok("something_new", .keep(.temporary)),
    ]

    @Test(arguments: cases)
    func settleDecisionFollowsTheServerAnswer(_ c: Case) {
        #expect(AppStoreRedeemOutcome.from(c.answer) == c.expected)
    }

    @Test func onlySettledOutcomesFinishTheTransaction() {
        #expect(AppStoreRedeemOutcome.credited(capped: false).finishesTransaction)
        #expect(AppStoreRedeemOutcome.credited(capped: true).finishesTransaction)
        #expect(AppStoreRedeemOutcome.alreadyCredited.finishesTransaction)
        #expect(AppStoreRedeemOutcome.discard(.refunded).finishesTransaction)
        #expect(!AppStoreRedeemOutcome.keep(.refunded).finishesTransaction)
        #expect(!AppStoreRedeemOutcome.keep(.temporary).finishesTransaction)
        #expect(!AppStoreRedeemOutcome.keep(.held).finishesTransaction)
    }

    @Test func redeemPostsTheSignedTransactionWithTheBearerToken() async throws {
        let log = AppStoreRequestLog()
        let client = appStoreStubbedClient(log) { _ in (200, #"{"status":"credited","balance_micros":4990000}"#) }

        let response = try await client.redeemAppStore(signedTransaction: "header.payload.signature", token: "device-token")

        #expect(response == AppStoreRedeemResponse(status: "credited", balanceMicros: 4_990_000))
        let request = try #require(log.requests.first)
        #expect(request.method == "POST")
        #expect(request.path == "/v1/ai/topup/appstore")
        #expect(request.authorization == "Bearer device-token")
        #expect(request.body == ["signed_transaction": "header.payload.signature"])
    }

    @Test func accountTokenIsFetchedWithAGetAndParsed() async throws {
        let log = AppStoreRequestLog()
        let client = appStoreStubbedClient(log) { _ in (200, #"{"token":"6f1c2a52-8d0b-4c1e-9a77-3b5d2e0f4c11"}"#) }

        let token = try await client.appStoreAccountToken(token: "device-token")

        #expect(token == UUID(uuidString: "6F1C2A52-8D0B-4C1E-9A77-3B5D2E0F4C11"))
        let request = try #require(log.requests.first)
        #expect(request.method == "GET")
        #expect(request.path == "/v1/ai/appstore/account-token")
        #expect(request.authorization == "Bearer device-token")
    }

    @Test func aTokenThatIsNotAUUIDIsABadResponse() async {
        let client = appStoreStubbedClient(AppStoreRequestLog()) { _ in (200, #"{"token":"not-a-uuid"}"#) }

        await #expect(throws: LicenseClientError.badResponse) {
            try await client.appStoreAccountToken(token: "device-token")
        }
    }

    @Test func accountTokenErrorsDecodeAsAPIErrors() async {
        let client = appStoreStubbedClient(AppStoreRequestLog()) { _ in
            (403, #"{"code":"email_required","message":"Sign in with an email to buy AI credit"}"#)
        }

        await #expect(throws: APIError(code: "email_required", message: "Sign in with an email to buy AI credit")) {
            try await client.appStoreAccountToken(token: "device-token")
        }
    }
}
