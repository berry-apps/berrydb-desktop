import AppKit
import BerryCore
import BerryStore
import Foundation
import SwiftUI
import Testing

@testable import BerryAI
@testable import BerryUI

/// Replays one long answer through the real transport, session and message
/// views, for a recording in Instruments or for the figures it prints. It
/// takes several seconds and asserts nothing about time, so it runs only when
/// asked for:
///
///     BERRYDB_AI_REPLAY=1 swift test --filter AIStreamReplayTests
@MainActor
@Suite("AI stream replay", .enabled(if: ProcessInfo.processInfo.environment["BERRYDB_AI_REPLAY"] == "1"))
struct AIStreamReplayTests {
    private struct TranscriptView: View {
        let session: AISession

        var body: some View {
            ScrollView {
                VStack {
                    ForEach(session.transcript) { turn in
                        TurnView(
                            turn: turn,
                            isStreaming: session.isStreaming && turn.id == session.transcript.last?.id
                        )
                        .equatable()
                    }
                }
            }
        }
    }

    /// 1,000 deltas, one every 5 ms, the answer's end, and then two seconds
    /// before the server closes the stream.
    @Test func replaysOneThousandDeltasAndADiagram() async throws {
        let session = AISession(
            transport: AIClient(
                baseURL: URL(string: "http://\(ReplayURLProtocol.host)/")!, token: { "test-token" },
                session: ReplayURLProtocol.makeSession(), capabilityCompatibility: .allowHeaderlessLegacy
            ),
            executor: NoTools(), dialect: "postgres", schemaDigest: "d", store: try BerryStore(path: ":memory:")
        )
        let hosting = NSHostingView(rootView: TranscriptView(session: session))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 800), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = hosting

        let clock = ContinuousClock()
        var turnEnded: ContinuousClock.Instant?
        var longestGap = Duration.zero
        let send = Task {
            await session.send("replay")
            return clock.now
        }
        // Lays the window out as the display would, and measures how long
        // the main actor kept anything else waiting.
        var previous = clock.now
        while session.transcript.isEmpty || session.isStreaming {
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 8_000_000)
            longestGap = max(longestGap, clock.now - previous)
            previous = clock.now
        }
        turnEnded = clock.now
        hosting.layoutSubtreeIfNeeded()
        let sendReturned = await send.value

        #expect(session.transcript.last?.text == ReplayURLProtocol.answer)
        let completeSent = try #require(ReplayURLProtocol.completeSent.value)
        let ended = try #require(turnEnded)
        print("replay: turn ended \(ended - completeSent) after message.complete was sent")
        print("replay: send returned \(sendReturned - completeSent) after message.complete was sent")
        print("replay: longest wait for the main actor \(longestGap)")
    }
}

private struct NoTools: AIToolExecutor {
    var toolSpecs: [AIToolSpec] { [] }
    func execute(_ call: AIToolCall) async -> ToolOutcome { .ok("{}") }
}

/// Sends the synthetic answer at a fixed pace from a thread of its own.
private final class ReplayURLProtocol: URLProtocol, @unchecked Sendable {
    static let host = "ai-stream-replay.test"

    final class Instant: @unchecked Sendable {
        private let lock = NSLock()
        private var instant: ContinuousClock.Instant?
        var value: ContinuousClock.Instant? { lock.withLock { instant } }
        func markNow() { lock.withLock { instant = ContinuousClock().now } }
    }

    static let completeSent = Instant()

    static let deltas: [String] = {
        var pieces: [String] = []
        for section in 0..<49 {
            pieces += ["## Part \(section)\n\n", "The table ", "**orders** ", "has ", "\(section * 37) rows ", "and "]
            pieces += ["a key on ", "`customer_id`", ".\n\n", "- first ", "point\n", "- second ", "point\n\n"]
            pieces += ["```sql\n", "SELECT * ", "FROM orders ", "WHERE id = \(section);\n", "```\n", "\n", "Done.\n\n"]
        }
        pieces += ["```mermaid\n", "erDiagram\n", "  CUSTOMER ", "||--o{ ", "ORDER : places\n", "```\n"]
        while pieces.count < 1_000 { pieces.append("word \(pieces.count) ") }
        return pieces
    }()

    static let answer = deltas.joined()

    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReplayURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.path.hasSuffix("/messages") else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        Thread.detachNewThread { [self] in
            for (index, text) in Self.deltas.enumerated() {
                send("message.delta", ["text": text, "round": 0, "segment_id": "a-r0", "provisional": true, "seq": index])
                Thread.sleep(forTimeInterval: 0.005)
            }
            Self.completeSent.markNow()
            send("message.complete", ["usage": ["total_tokens": 1_000], "sell_micros": 1_200])
            Thread.sleep(forTimeInterval: 2)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private func send(_ event: String, _ data: [String: Any]) {
        let json = String(decoding: try! JSONSerialization.data(withJSONObject: data), as: UTF8.self)
        client?.urlProtocol(self, didLoad: Data("event: \(event)\ndata: \(json)\n\n".utf8))
    }
}
