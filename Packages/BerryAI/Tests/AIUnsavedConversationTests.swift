import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryAI
@testable import BerryStore

/// What becomes of a conversation while the local store takes no writes. A
/// trigger refuses the rows, as a full disk or a store held by another
/// process does.
@MainActor
@Suite("AI conversation the store cannot take", .timeLimit(.minutes(2)))
struct AIUnsavedConversationTests {
    @Test(arguments: ["ai_thread", "ai_message"])
    func whatWasSaidMeanwhileIsSavedOnceAndInOrder(refused table: String) async throws {
        let store = try BerryStore(path: ":memory:")
        let transport = OpenStreamTransport(["One.", "Two.", "Three."].map { [.delta($0), .complete(totalTokens: 1)] })
        let saves = ConversationSaves(store: store)
        let session = makeSession(transport, store: store, saves: saves)

        try refuseRows(of: table, in: store)
        await session.send("first")
        await session.send("second")
        #expect(session.transcript.map(\.text) == ["first", "One.", "second", "Two."])
        #expect(transport.requests.last?.context?.recentMessages.map(\.content) == ["first", "One."])
        #expect(session.lastError == nil)
        #expect(saves.isBehind)

        try acceptRows(of: table, in: store)
        await session.send("third")
        #expect(!saves.isBehind)
        #expect(transport.requests.last?.context?.recentMessages.map(\.content) == ["first", "One.", "second", "Two."])
        let saved = try store.activeAIMessages(threadID: threadID(of: session))
        #expect(saved.map(\.content) == ["first", "One.", "second", "Two.", "third", "Three."])
        #expect(saved.map(\.seq) == Array(0..<6))
        #expect(try store.aiThreads(dialect: "postgres").map(\.title) == ["first"])
        #expect(session.transcript.map(\.messageID) == saved.map(\.id))
    }

    /// The messages that wait are older than the recent ones the context
    /// always holds, and no summary covers them.
    @Test func aLongUnsavedConversationStaysInTheContext() async throws {
        let store = try BerryStore(path: ":memory:")
        let questions = (0...AIConversationPolicy.summaryThreshold / 2 + 1).map { "question \($0)" }
        let transport = OpenStreamTransport(questions.map { _ in [.delta("Answer."), .complete(totalTokens: 1)] })
        let session = makeSession(transport, store: store)

        try refuseRows(of: "ai_message", in: store)
        for question in questions { await session.send(question) }

        let sent = try #require(transport.requests.last?.context?.recentMessages)
        #expect(sent.filter { $0.role == "user" }.map(\.content) == Array(questions.dropLast()))
    }

    /// A reconnect replaces the session and hands it the transcript. A
    /// conversation opened from the history is read from the store instead.
    @Test func anotherSessionOfThePanelSavesWhatWaits() async throws {
        let store = try BerryStore(path: ":memory:")
        let transport = OpenStreamTransport(["One.", "Two.", "Else."].map { [.delta($0), .complete(totalTokens: 1)] })
        let saves = ConversationSaves(store: store)
        let first = makeSession(transport, store: store, saves: saves)
        await first.send("first")
        let thread = try threadID(of: first)
        try refuseRows(of: "ai_message", in: store)
        await first.send("second")

        let next = makeSession(transport, store: store, saves: saves)
        await next.openThread(thread.uuidString)
        #expect(next.transcript.map(\.text) == ["first", "One.", "second", "Two."])
        next.startNewThread()
        try acceptRows(of: "ai_message", in: store)
        await next.send("something else")

        #expect(try store.activeAIMessages(threadID: thread).map(\.content) == ["first", "One.", "second", "Two."])
        #expect(try store.activeAIMessages(threadID: threadID(of: next)).map(\.content) == ["something else", "Else."])
    }

    @Test func aDeletedConversationIsNotSavedLater() async throws {
        let store = try BerryStore(path: ":memory:")
        let transport = OpenStreamTransport(["One.", "Two."].map { [.delta($0), .complete(totalTokens: 1)] })
        let saves = ConversationSaves(store: store)
        let session = makeSession(transport, store: store, saves: saves)
        try refuseRows(of: "ai_thread", in: store)
        await session.send("first")
        await session.deleteThread(try threadID(of: session).uuidString)
        #expect(!saves.isBehind)

        try acceptRows(of: "ai_thread", in: store)
        await session.send("second")
        #expect(try store.aiThreads(dialect: "postgres").map(\.title) == ["second"])
    }

    @Test func quittingTriesOnceMore() async throws {
        let store = try BerryStore(path: ":memory:")
        let transport = OpenStreamTransport([[.delta("One."), .complete(totalTokens: 1)]])
        let session = makeSession(transport, store: store)
        try refuseRows(of: "ai_message", in: store)
        await session.send("first")
        try acceptRows(of: "ai_message", in: store)

        await AISession.waitForTurnSaves()
        #expect(try store.activeAIMessages(threadID: threadID(of: session)).map(\.content) == ["first", "One."])
    }

    // MARK: - Editing

    /// The waiting messages belong to the path the edit would leave.
    @Test func anEditWaitsUntilTheConversationIsSaved() async throws {
        let store = try BerryStore(path: ":memory:")
        let transport = OpenStreamTransport(["One.", "Two."].map { [.delta($0), .complete(totalTokens: 1)] })
        let saves = ConversationSaves(store: store)
        let session = makeSession(transport, store: store, saves: saves)
        await session.send("first")
        let question = try #require(session.transcript.first?.messageID)
        try refuseRows(of: "ai_message", in: store)
        await session.send("second")

        #expect(session.prepareEdit(messageID: question, newText: "edited") == nil)
        #expect(session.transcript.map(\.text) == ["first", "One.", "second", "Two."])

        // The refused edit is what has them saved: nothing else is sent.
        try acceptRows(of: "ai_message", in: store)
        #expect(session.prepareEdit(messageID: question, newText: "edited") == nil)
        try await until { await !saves.isBehind }
        #expect(session.prepareEdit(messageID: question, newText: "edited") != nil)
    }

    @Test func changingTheVersionSavesWhatWaitsFirst() async throws {
        let store = try BerryStore(path: ":memory:")
        let transport = OpenStreamTransport(["One.", "Two.", "Three."].map { [.delta($0), .complete(totalTokens: 1)] })
        let saves = ConversationSaves(store: store)
        let session = makeSession(transport, store: store, saves: saves)
        await session.send("first")
        let question = try #require(session.transcript.first?.messageID)
        await session.run(try #require(session.prepareEdit(messageID: question, newText: "edited")))
        try refuseRows(of: "ai_message", in: store)
        await session.send("second")

        await session.selectSibling(messageID: question)
        #expect(session.transcript.map(\.text) == ["edited", "Two.", "second", "Three."])

        try acceptRows(of: "ai_message", in: store)
        await session.selectSibling(messageID: question)
        #expect(session.transcript.map(\.text) == ["first", "One."])
        #expect(!saves.isBehind)
        let edited = try #require(session.siblings(of: question).last)
        await session.selectSibling(messageID: edited)
        #expect(session.transcript.map(\.text) == ["edited", "Two.", "second", "Three."])
    }

    /// The store has a message a moment before it stops counting as waiting.
    @Test func aConversationOpenedDuringASaveShowsEachMessageOnce() async throws {
        let store = try BerryStore(path: ":memory:")
        let transport = OpenStreamTransport([[.delta("One."), .complete(totalTokens: 1)]])
        let saves = ConversationSaves(store: store)
        let session = makeSession(transport, store: store, saves: saves)
        try refuseRows(of: "ai_message", in: store)
        await session.send("first")
        let thread = try threadID(of: session)
        try acceptRows(of: "ai_message", in: store)
        _ = try await store.appendAITurnAsync(
            threadID: thread, messages: saves.waitingMessages(in: thread), titleIfUntitled: nil, updatedAt: Date()
        )

        await session.openThread(thread.uuidString)
        #expect(session.transcript.map(\.text) == ["first", "One."])
    }

    @Test func anEditTheStoreRefusesLeavesTheConversationAsItIs() async throws {
        let store = try BerryStore(path: ":memory:")
        let transport = OpenStreamTransport([[.delta("One."), .complete(totalTokens: 1)]])
        let session = makeSession(transport, store: store)
        await session.send("first")
        let question = try #require(session.transcript.first?.messageID)
        try refuseRows(of: "ai_thread", in: store, on: "UPDATE")

        #expect(session.prepareEdit(messageID: question, newText: "edited") == nil)
        #expect(session.transcript.map(\.text) == ["first", "One."])
        #expect(session.lastError != nil)
    }

    // MARK: - Helpers

    private func makeSession(
        _ transport: OpenStreamTransport, store: BerryStore, saves: ConversationSaves? = nil
    ) -> AISession {
        AISession(
            transport: transport, executor: NoTools(), dialect: "postgres", schemaDigest: "d", store: store,
            saves: saves
        )
    }

    private func threadID(of session: AISession) throws -> UUID {
        try #require(session.currentThreadID.flatMap(UUID.init(uuidString:)))
    }

    private func refuseRows(of table: String, in store: BerryStore, on action: String = "INSERT") throws {
        try store.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuse_\(table) BEFORE \(action) ON \(table)
                BEGIN SELECT RAISE(ABORT, 'database or disk is full'); END
                """)
        }
    }

    private func acceptRows(of table: String, in store: BerryStore) throws {
        try store.write { try $0.execute(sql: "DROP TRIGGER refuse_\(table)") }
    }

    private struct NoTools: AIToolExecutor {
        var toolSpecs: [AIToolSpec] { [] }
        func execute(_ call: AIToolCall) async -> ToolOutcome { .ok("{}") }
    }
}
