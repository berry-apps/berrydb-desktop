import BerryCore
import BerryStore
import Foundation
import Observation

/// Writes the assistant's conversations to the store, and keeps what the
/// store did not take, as while the disk is full or another process holds
/// the file, until a later save takes it. Shared by the sessions of a panel,
/// since a reconnect replaces the session but not the conversation.
@MainActor
@Observable
public final class ConversationSaves {
    /// One turn that is over, with its messages as they will be stored.
    struct Turn {
        let threadID: UUID
        let messages: [AIMessageRecord]
        let title: String?
        /// Told of the stored messages and, when a user message is among
        /// them, of the thread's sibling groups with it included.
        let onSaved: @MainActor ([AIMessageRecord], [UUID?: [UUID]]?) -> Void
    }

    /// Whether messages are waiting after a save that failed.
    public private(set) var isBehind = false

    @ObservationIgnored private let store: BerryStore
    @ObservationIgnored private var threads: [AIThreadRecord] = []
    @ObservationIgnored private var turns: [(id: UUID, turn: Turn)] = []
    @ObservationIgnored private var lastSave: Task<[AIMessageRecord], Never>?
    /// Kept for the app's termination: a panel can be gone while its
    /// messages wait.
    private static var behind: [ObjectIdentifier: ConversationSaves] = [:]

    public init(store: BerryStore) {
        self.store = store
    }

    func add(_ thread: AIThreadRecord) { threads.append(thread) }
    func add(_ turn: Turn) { turns.append((UUID(), turn)) }

    /// The messages of a thread that are not in the store yet, oldest first.
    func waitingMessages(in threadID: UUID) -> [AIMessageRecord] {
        turns.filter { $0.turn.threadID == threadID }.flatMap(\.turn.messages)
    }

    /// Drops what waits of a deleted conversation, which a later save would
    /// bring back.
    func forget(threadID: UUID) {
        threads.removeAll { $0.id == threadID }
        turns.removeAll { $0.turn.threadID == threadID }
        if turns.isEmpty { noteOutcome() }
    }

    /// Writes everything that waits, oldest first, and returns the messages
    /// it stored. Runs in a task of its own, one after another: GRDB drops a
    /// write whose task was cancelled, and two writers would store a turn
    /// twice.
    @discardableResult
    func save() async -> [AIMessageRecord] {
        let task = Task { [previous = lastSave] in
            _ = await previous?.value
            return await writeWaiting()
        }
        lastSave = task
        return await task.value
    }

    /// Tries once more for every panel, open or closed.
    static func saveAllBehind() async {
        for saves in Array(behind.values) { await saves.save() }
    }

    private func writeWaiting() async -> [AIMessageRecord] {
        var saved: [AIMessageRecord] = []
        do {
            while let thread = threads.first {
                try await store.saveAIThreadAsync(thread)
                threads.removeAll { $0.id == thread.id }
            }
            while let (id, turn) = turns.first {
                let records = try await write(turn)
                turns.removeAll { $0.id == id }
                saved += records
                var siblings: [UUID?: [UUID]]?
                if records.contains(where: { $0.role == "user" }) {
                    siblings = try? await store.siblingGroupsAsync(threadID: turn.threadID)
                }
                turn.onSaved(records, siblings)
            }
        } catch {
            // The error's own text can quote the statement's arguments,
            // which are the conversation.
            DiagnosticLog.default.event("conversation not saved", detail: "error=\(type(of: error))")
        }
        noteOutcome()
        return saved
    }

    /// Only the display-level user/assistant text is kept, not intermediate
    /// tool-call/tool-result messages, so the next turn's context is slightly
    /// less detailed there, but display and summary continuity holds.
    private func write(_ turn: Turn) async throws -> [AIMessageRecord] {
        let interval = AIStreamSignposts.signposter.beginInterval("save turn")
        defer { AIStreamSignposts.signposter.endInterval("save turn", interval) }
        return try await store.appendAITurnAsync(
            threadID: turn.threadID, messages: turn.messages, titleIfUntitled: turn.title,
            updatedAt: turn.messages.last?.createdAt ?? Date()
        )
    }

    private func noteOutcome() {
        isBehind = !turns.isEmpty
        Self.behind[ObjectIdentifier(self)] = isBehind ? self : nil
    }
}
