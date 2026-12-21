import BerryCore
import Foundation
import Testing

@testable import BerryAI

/// In-process HTTP stub for `AIClient` that can set response headers, so a
/// test can send a `Content-Type` the way a reverse proxy would. Kept as its
/// own private copy, following `AITransportReauthTests.swift`.
private final class ErrorBodyStubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]

    static func session(host: String, handler: @escaping Handler) -> URLSession {
        lock.lock()
        handlers[host] = handler
        lock.unlock()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ErrorBodyStubURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        lock.lock(); defer { lock.unlock() }
        return handlers[host] != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let handler = request.url?.host.flatMap { Self.handlers[$0] }
        Self.lock.unlock()
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (response, data) = handler(request)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// The shape of the 500 page nginx serves when the AI backend behind it
/// fails, with an inline script of the kind a CDN injects into it.
let nginxErrorPage = """
<html>
<head><title>500 Internal Server Error</title></head>
<body>
<center><h1>500 Internal Server Error</h1></center>
<hr><center>nginx</center>
<script>(function(){if(document.body){var f=document.createElement('iframe');f.height=1;f.width=1;f.style.visibility='hidden';document.body.appendChild(f);var d=f.contentDocument,s=d.createElement('script');s.src='/challenge/main.js?id=0000000000000000';d.getElementsByTagName('head')[0].appendChild(s)}})();</script></body>
</html>
"""

private func makeClient(host: String, status: Int, headers: [String: String]?, body: Data) -> AIClient {
    let session = ErrorBodyStubURLProtocol.session(host: host) { request in
        (
            HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!,
            body
        )
    }
    return AIClient(baseURL: URL(string: "http://\(host)/")!, token: { "token" }, session: session)
}

private func badResponse(from operation: () async throws -> Void) async -> (code: Int, message: String?)? {
    do {
        try await operation()
    } catch let AITransportError.badResponse(code, message) {
        return (code, message)
    } catch {
        Issue.record("expected badResponse, got \(error)")
    }
    return nil
}

/// A byte stream of `total` bytes that counts how many were pulled.
private struct CountingBytes: AsyncSequence {
    typealias Element = UInt8

    final class Counter: @unchecked Sendable {
        var pulled = 0
    }

    let total: Int
    let counter = Counter()

    struct AsyncIterator: AsyncIteratorProtocol {
        let total: Int
        let counter: Counter

        mutating func next() async -> UInt8? {
            guard counter.pulled < total else { return nil }
            counter.pulled += 1
            return UInt8(ascii: "a")
        }
    }

    func makeAsyncIterator() -> AsyncIterator { AsyncIterator(total: total, counter: counter) }
}

/// A reverse proxy in front of the AI backend answers a failure with its own
/// HTML page. That page is not a message for a person, so the transport must
/// not carry it into the error the panel and the diagnostic log show.
@Suite("AIClient error bodies that are not JSON")
struct AIErrorBodyTests {
    @Test func anHTMLPageFromAProxyCarriesNoMessage() async {
        let client = makeClient(
            host: "html-content-type.test", status: 500,
            headers: ["Content-Type": "text/html; charset=utf-8"], body: Data(nginxErrorPage.utf8)
        )
        let failure = await badResponse { _ = try await client.createThread(dialect: "postgres", schemaDigest: "x") }
        #expect(failure?.code == 500)
        #expect(failure?.message == nil)
    }

    /// Without a `Content-Type` header, the body itself is checked for
    /// markup.
    @Test func anHTMLPageWithoutAContentTypeCarriesNoMessage() async {
        let client = makeClient(
            host: "html-no-content-type.test", status: 502, headers: nil, body: Data(nginxErrorPage.utf8)
        )
        let failure = await badResponse { try await client.deleteThread(id: "t1") }
        #expect(failure?.code == 502)
        #expect(failure?.message == nil)
    }

    @Test func anHTMLPageOnTheStreamingRouteCarriesNoMessage() async {
        let client = makeClient(
            host: "html-stream.test", status: 500,
            headers: ["Content-Type": "text/html"], body: Data(nginxErrorPage.utf8)
        )
        let failure = await badResponse {
            for try await _ in client.postMessage(threadID: "t1", text: "hi", tools: []) {}
        }
        #expect(failure?.code == 500)
        #expect(failure?.message == nil)
    }

    /// A proxy that labels its page as JSON or plain text is caught by the
    /// body check.
    @Test func anHTMLPageWithTheWrongContentTypeCarriesNoMessage() {
        for contentType in ["application/json", "text/plain; charset=utf-8"] {
            #expect(AIClient.parseErrorMessage(from: Data(nginxErrorPage.utf8), contentType: contentType) == nil,
                    "\(contentType)")
        }
    }

    /// The stream's failure is written to the diagnostic log with the error
    /// in it. The page must not be part of that line.
    @Test func theDiagnosticLogLineForAStreamedHTMLPageHasNoPage() async throws {
        let client = makeClient(
            host: "html-stream-log.test", status: 500,
            headers: ["Content-Type": "text/html"], body: Data(nginxErrorPage.utf8)
        )
        let threadID = "t-\(UUID().uuidString)"
        _ = await badResponse {
            for try await _ in client.postMessage(threadID: threadID, text: "hi", tools: []) {}
        }
        DiagnosticLog.default.flush()
        let log = try String(contentsOf: DiagnosticLog.default.fileURL, encoding: .utf8)
        let line = try #require(
            log.split(separator: "\n").first { $0.contains("producer: SSE loop threw thread=\(threadID) ") },
            "no log line for the failed stream"
        )
        #expect(line.contains("statusCode: 500"))
        #expect(!line.contains("<"))
        #expect(!line.contains("script"))
    }

    @Test func aJSONMessageFromTheBackendIsKept() async throws {
        let body = try JSONSerialization.data(withJSONObject: ["error": "provider unavailable"])
        let client = makeClient(
            host: "json-error.test", status: 503,
            headers: ["Content-Type": "application/json"], body: body
        )
        let failure = await badResponse { _ = try await client.createThread(dialect: "postgres", schemaDigest: "x") }
        #expect(failure?.code == 503)
        #expect(failure?.message == "provider unavailable")
    }

    @Test func aShortPlainTextMessageIsKept() {
        #expect(AIClient.parseErrorMessage(from: Data("upstream timed out".utf8), contentType: "text/plain") == "upstream timed out")
    }

    @Test func aLongPlainTextBodyIsTruncated() throws {
        let text = String(repeating: "é", count: 5000)
        let message = try #require(AIClient.parseErrorMessage(from: Data(text.utf8), contentType: "text/plain"))
        #expect(message.count <= AIErrorBody.maxMessageLength + 1)
        #expect(message.hasSuffix("…"))
        #expect(message.hasPrefix("ééé"))
    }

    /// An error body is read only up to a cap: the start is enough to tell
    /// JSON from a page, and a large page or an endless upstream must not be
    /// buffered whole.
    @Test func anErrorBodyIsReadOnlyUpToTheCap() async throws {
        let bytes = CountingBytes(total: 1024 * 1024)
        let data = try await AIErrorBody.collect(bytes)
        #expect(data.count == AIErrorBody.maxBodyBytes)
        #expect(bytes.counter.pulled == AIErrorBody.maxBodyBytes)
    }

    @Test func aShortErrorBodyIsReadWhole() async throws {
        let bytes = CountingBytes(total: 10)
        let data = try await AIErrorBody.collect(bytes)
        #expect(data == Data(repeating: UInt8(ascii: "a"), count: 10))
    }

    /// The streaming route reads its error body through the cap and still
    /// recognises a page that is longer than it.
    @Test func aLongHTMLPageOnTheStreamingRouteCarriesNoMessage() async {
        let page = nginxErrorPage + String(repeating: "<!-- padding -->\n", count: 20_000)
        let client = makeClient(
            host: "long-html-stream.test", status: 502,
            headers: ["Content-Type": "text/html"], body: Data(page.utf8)
        )
        let failure = await badResponse {
            for try await _ in client.postMessage(threadID: "t1", text: "hi", tools: []) {}
        }
        #expect(failure?.code == 502)
        #expect(failure?.message == nil)
    }

    @Test func markupIsRecognisedByContentTypeOrBody() {
        #expect(AIErrorBody.isMarkupContentType("text/html; charset=utf-8"))
        #expect(AIErrorBody.isMarkupContentType("Application/XHTML+XML"))
        #expect(!AIErrorBody.isMarkupContentType("application/json"))
        #expect(!AIErrorBody.isMarkupContentType(nil))
        #expect(AIErrorBody.looksLikeMarkup("\n  <!DOCTYPE html><html></html>"))
        #expect(AIErrorBody.looksLikeMarkup(nginxErrorPage))
        #expect(!AIErrorBody.looksLikeMarkup("provider unavailable"))
        #expect(!AIErrorBody.looksLikeMarkup("< 5 tokens left"))
    }
}

/// The text the panel shows for a failed request.
@MainActor
@Suite("AISession.describe for server errors")
struct AIServerErrorDescriptionTests {
    @Test func anHTMLPageIsNeverShownAndTheStatusIsKept() {
        let text = AISession.describe(AITransportError.badResponse(statusCode: 500, message: nginxErrorPage))
        #expect(!text.contains("<"))
        #expect(!text.contains("script"))
        #expect(AISession.serverUnavailableStatus(in: text) == 500)
    }

    @Test func aServerErrorWithoutAMessageSaysTheServerIsUnavailable() {
        let text = AISession.describe(AITransportError.badResponse(statusCode: 503, message: nil))
        #expect(AISession.serverUnavailableStatus(in: text) == 503)
    }

    /// A 4xx page is not a temporary outage, so it gets the unexpected-status
    /// code instead.
    @Test func aClientErrorPageGivesTheUnexpectedStatusCode() {
        let text = AISession.describe(AITransportError.badResponse(statusCode: 413, message: "<html><body>413</body></html>"))
        #expect(!text.contains("<"))
        #expect(AISession.unexpectedStatus(in: text) == 413)
        #expect(AISession.serverUnavailableStatus(in: text) == nil)
    }

    @Test func aBackendMessageAndTheSpecialCodesAreUnchanged() {
        #expect(AISession.describe(AITransportError.badResponse(statusCode: 503, message: "provider unavailable"))
            == "AI Server error (HTTP 503): provider unavailable")
        #expect(AISession.describe(AITransportError.badResponse(statusCode: 403, message: AISession.signInRequiredCode))
            == AISession.signInRequiredCode)
        #expect(AISession.describe(AITransportError.badResponse(statusCode: 409, message: "control_token_expired"))
            .contains("timed out"))
    }

    /// A backend message that opens with a placeholder in angle brackets is
    /// still a message, not a page.
    @Test func aBackendMessageThatStartsWithAnAngleBracketIsKept() {
        #expect(AISession.describe(AITransportError.badResponse(statusCode: 400, message: "<thread_id> is invalid"))
            == "AI Server error (HTTP 400): <thread_id> is invalid")
        #expect(AISession.describe(AITransportError.badResponse(statusCode: 503, message: "<model> unavailable"))
            == "AI Server error (HTTP 503): <model> unavailable")
        #expect(AISession.describe(AITransportError.badResponse(statusCode: 502, message: "<htmlish> value"))
            == "AI Server error (HTTP 502): <htmlish> value")
    }

    @Test func aPageInAMessageIsRecognisedByItsOpeningTag() {
        for page in [
            "<!DOCTYPE html><html></html>", "<HTML><body></body></HTML>", "<?xml version=\"1.0\"?><error/>",
            "  <head><title>502</title></head>", "<body>502</body>", "<html>",
        ] {
            #expect(AISession.serverUnavailableStatus(
                in: AISession.describe(AITransportError.badResponse(statusCode: 502, message: page))
            ) == 502, "\(page)")
        }
    }

    @Test func onlyTheStatusCodesCarryAStatus() {
        #expect(AISession.serverUnavailableStatus(in: "AI Server error (HTTP 500): boom") == nil)
        #expect(AISession.serverUnavailableStatus(in: AISession.serverUnavailableCodePrefix + "abc") == nil)
        #expect(AISession.unexpectedStatus(in: "AI Server error (HTTP 404): gone") == nil)
        #expect(AISession.unexpectedStatus(in: AISession.serverUnavailableCodePrefix + "500") == nil)
    }
}
