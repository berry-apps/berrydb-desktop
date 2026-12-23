import Foundation

/// The stream of one message request, and the stop that can end its turn
/// before the answer is complete.
///
/// The server also stops a turn when its stream closes, but it learns that
/// only from the connection, which a proxy in between can keep open. So a
/// stop first asks, by the turn's id, and closes the stream after the answer.
/// A turn the server has not named yet can only be stopped by closing its
/// request.
final class AITurnStream: @unchecked Sendable {
    /// Asks the server to stop the turn with this id, on behalf of the token
    /// that started it. Returns within a bounded time, whatever the outcome.
    typealias Cancel = @Sendable (_ turnID: String, _ authorization: String) async -> Void

    private let threadID: String
    private let cancel: Cancel
    private let lock = NSLock()
    private var reading: Task<Void, Never>?
    private var accepted: (turnID: String, authorization: String)?
    private var isTurnOver = false
    private var stopping: Task<Void, Never>?

    init(threadID: String, cancel: @escaping Cancel) {
        self.threadID = threadID
        self.cancel = cancel
    }

    var isStopped: Bool { lock.withLock { stopping != nil } }

    /// `task` reads the stream; cancelling it closes the connection.
    func read(in task: Task<Void, Never>) {
        lock.withLock { reading = task }
    }

    /// The server started the turn. `authorization` is the header of the
    /// request it accepted: it knows the turn only by that token.
    func accept(turnID: String?, authorization: String?) {
        guard let turnID, Self.isUsable(turnID), let authorization else { return }
        lock.withLock { accepted = (turnID, authorization) }
    }

    /// After any of these the server has ended the turn: the answer is
    /// complete, it waits for the user's reply in a new request, or it was
    /// stopped. An `error` event is not one of them, because the root agent
    /// can go on after a sub-agent's.
    func note(_ event: AIStreamEvent) {
        guard event.threadID == nil || event.threadID == threadID else { return }
        switch event.event {
        case .complete, .interactionRequired, .turnCancelled:
            lock.withLock { isTurnOver = true }
        default:
            break
        }
    }

    /// Stops the turn. Every call after the first returns the same stop.
    @discardableResult
    func stop() -> Task<Void, Never> {
        lock.withLock {
            if let stopping { return stopping }
            let task = Task { [cancel, reading, turn = isTurnOver ? nil : accepted] in
                if let turn { await cancel(turn.turnID, turn.authorization) }
                reading?.cancel()
            }
            stopping = task
            return task
        }
    }

    /// The id comes from the server and becomes part of a request's path.
    private static func isUsable(_ turnID: String) -> Bool {
        guard !turnID.isEmpty, turnID.utf8.count <= 64 else { return false }
        return turnID.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "-"), UInt8(ascii: "_"):
                return true
            default:
                return false
            }
        }
    }
}

/// The streams of one client that are still open, by thread. A thread has one
/// running turn, so the newest stream replaces an older one that is only
/// being closed.
final class AITurnStreams: @unchecked Sendable {
    private let lock = NSLock()
    private var streams: [String: AITurnStream] = [:]

    func add(_ stream: AITurnStream, threadID: String) {
        lock.withLock { streams[threadID] = stream }
    }

    func remove(_ stream: AITurnStream, threadID: String) {
        lock.withLock {
            if streams[threadID] === stream { streams[threadID] = nil }
        }
    }

    func stream(threadID: String) -> AITurnStream? {
        lock.withLock { streams[threadID] }
    }
}
