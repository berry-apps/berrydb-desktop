import BerryCore
import Foundation
import os

/// Passes stream events on in order, joining `message.delta` events that
/// arrive faster than the panel can draw them.
///
/// Every delta changes the transcript, and SwiftUI then updates the whole
/// view graph once for it. At 200 deltas a second those updates filled the
/// main thread and grew with the answer, so the panel fell about a second
/// behind the stream. A window of 33 ms bounds them to 30 a second.
///
/// The first delta after a quiet window goes out at once, so a slow stream is
/// never delayed. Any other event, a delta of another thread or segment, and
/// 8 KB of text send what is held first.
final class DeltaCoalescer: @unchecked Sendable {
    private static let maxBytes = 8 * 1_024

    private struct Held {
        let threadID: String?
        let round: Int?
        let segmentID: String?
        let provisional: Bool?
        var text: String

        init(_ delta: AIEventDelta, threadID: String?) {
            self.threadID = threadID
            round = delta.round
            segmentID = delta.segmentID
            provisional = delta.provisional
            text = delta.text
        }

        func continues(with delta: AIEventDelta, threadID: String?) -> Bool {
            guard self.threadID == threadID, round == delta.round else { return false }
            return segmentID == delta.segmentID && provisional == delta.provisional
        }

        var event: AIStreamEvent {
            AIStreamEvent(threadID: threadID, event: .delta(AIEventDelta(
                text: text, round: round, segmentID: segmentID, provisional: provisional
            )))
        }
    }

    /// Calls its argument when a window is over. Replaceable so that a test
    /// ends the windows itself.
    typealias Timer = @Sendable (_ windowEnded: @escaping @Sendable () -> Void) -> Void

    private let lock = NSLock()
    private let timer: Timer
    private let emit: @Sendable (AIStreamEvent) -> Void
    private var held: Held?
    private var isWindowOpen = false
    /// Numbers what is passed on. `AISession` counts the same events, so a
    /// trace shows how far apart the two are.
    private var sequence = 0

    init(
        timer: @escaping Timer = { DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(33), execute: $0) },
        emit: @escaping @Sendable (AIStreamEvent) -> Void
    ) {
        self.timer = timer
        self.emit = emit
    }

    func add(_ event: AIStreamEvent) {
        lock.withLock {
            guard case let .delta(delta) = event.event else {
                sendHeld()
                send(event)
                return
            }
            guard isWindowOpen else {
                send(event)
                openWindow()
                return
            }
            if held?.continues(with: delta, threadID: event.threadID) == true {
                held?.text += delta.text
            } else {
                sendHeld()
                held = Held(delta, threadID: event.threadID)
            }
            if let held, held.text.utf8.count >= Self.maxBytes { sendHeld() }
        }
    }

    /// Passes on what is held. Called when the stream ends.
    func flush() {
        lock.withLock { sendHeld() }
    }

    // MARK: - With the lock held

    private func openWindow() {
        isWindowOpen = true
        timer { [weak self] in self?.windowEnded() }
    }

    private func sendHeld() {
        guard let held else { return }
        self.held = nil
        send(held.event)
    }

    private func send(_ event: AIStreamEvent) {
        sequence += 1
        let number = sequence
        AIStreamSignposts.signposter.emitEvent(
            "event produced", "\(number) \(event.event.diagnosticKind, privacy: .public)"
        )
        emit(event)
    }

    // MARK: -

    private func windowEnded() {
        lock.withLock {
            guard held != nil else {
                isWindowOpen = false
                return
            }
            sendHeld()
            openWindow()
        }
    }
}
