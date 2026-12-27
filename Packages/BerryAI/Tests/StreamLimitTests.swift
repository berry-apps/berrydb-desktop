import BerryCore
import Foundation
import Testing

@testable import BerryAI

/// What of an answer is held in memory before it can be shown has a limit.
@Suite("Limits of what is read")
struct StreamLimitTests {
    private func events(of text: String, lineLimit: Int = 20, eventLimit: Int = 50) async throws -> [SSERawEvent] {
        let bytes = AsyncStream<UInt8> { continuation in
            for byte in text.utf8 { continuation.yield(byte) }
            continuation.finish()
        }
        var events: [SSERawEvent] = []
        for try await event in sseEvents(from: bytes, lineLimit: lineLimit, eventLimit: eventLimit) { events.append(event) }
        return events
    }

    @Test func aLineUpToTheLimitIsRead() async throws {
        let value = String(repeating: "a", count: 14)
        #expect(try await events(of: "data: \(value)\n\n").map(\.data) == [value])
        await #expect(throws: StreamLimitError(sender: "The AI service", limit: 20)) {
            _ = try await events(of: "data: \(value)a\n\n")
        }
    }

    /// The lines of an event count together, and those of two events do not.
    @Test(arguments: ["\n", "\r\n"])
    func anEventUpToTheLimitIsRead(lineEnd: String) async throws {
        let line = "data: 01" + lineEnd
        let count = 50 / line.utf8.count
        let event = String(repeating: line, count: count) + lineEnd
        #expect(try await events(of: event + event + event).count == 3)
        await #expect(throws: StreamLimitError(sender: "The AI service", limit: 50)) {
            _ = try await events(of: line + event)
        }
    }

    @MainActor @Test func theErrorNamesTheLimit() {
        let error = StreamLimitError(sender: "The AI service", limit: StreamLimitError.line)
        #expect(error.localizedDescription.contains("1 MiB"))
        // The panel has the sentence in the language of the app.
        #expect(AISession.describe(error) == AISession.streamLimitCode)
    }

    @Test func theTextOfALargeEditorIsCutAndSaysSo() throws {
        let limit = QueryToolExecutor.ddlCharacterLimit
        let whole = String(repeating: "é", count: limit)
        #expect(TabTool.cut(whole) == whole)
        let cut = TabTool.cut(whole + "é")
        #expect(cut.hasPrefix(whole))
        #expect(cut.hasSuffix("(cut after \(limit) of \(limit + 1) characters)"))
    }

    private struct NoQuestions: AIApprovalGate {
        func approve(sql: String, danger: DangerLevel, autoApprovable: Bool) async -> Bool { false }
    }

    /// The panes share the limit, so that many of them are no way around it.
    @MainActor
    @Test func theListOfThePanesHasOneLimit() async throws {
        let limit = QueryToolExecutor.ddlCharacterLimit
        let panes = [limit - 10, 100, 5].enumerated().map { index, length in
            OpenTabsSnapshot.Pane(
                id: "editor:\(index)", number: index + 1, focused: index == 0, kind: "editor", title: "t",
                sql: String(repeating: "x", count: length)
            )
        }
        let executor = QueryToolExecutor(
            gate: NoQuestions(), onPropose: { _, _ in }, readOpenTabs: { OpenTabsSnapshot(panes: panes) }
        )
        let outcome = await executor.execute(AIToolCall(id: "1", name: "get_open_tabs", args: [:]))
        let json = try #require(outcome.resultJSON)
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        let texts = (object?["panes"] as? [[String: Any]] ?? []).compactMap { $0["sql"] as? String }
        #expect(texts.count == 3)
        #expect(texts.first?.count == limit - 10)
        #expect(texts.dropFirst().first?.hasSuffix("(cut after 10 of 100 characters)") == true)
        #expect(texts.last?.contains("(cut after 0 of 5 characters)") == true)
    }
}
