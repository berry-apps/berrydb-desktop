import Foundation

/// Limits the AI panel's follow-the-stream scrolling to one `scrollTo` per
/// `interval`.
///
/// Each streamed token changes the panel's scroll signal, but the message
/// it belongs to re-renders only on `MarkdownMessageView`'s 100 ms reparse
/// throttle, so most per-token scrolls targeted a layout that had not
/// changed and each one still cost a layout pass. Requests inside the
/// interval collapse into one trailing scroll, so the final token of a burst
/// is still followed.
struct TranscriptScrollThrottle {
    enum Decision: Equatable {
        case now
        case after(TimeInterval)
        case alreadyScheduled
    }

    /// Matches the reparse throttle: a shorter interval scrolls to layouts
    /// that have not changed yet.
    static let interval: TimeInterval = 0.1

    private var lastScroll: TimeInterval?
    private var trailingScheduled = false

    mutating func request(at now: TimeInterval) -> Decision {
        if trailingScheduled { return .alreadyScheduled }
        if let lastScroll, now - lastScroll < Self.interval {
            trailingScheduled = true
            return .after(Self.interval - (now - lastScroll))
        }
        lastScroll = now
        return .now
    }

    mutating func trailingScrollFired(at now: TimeInterval) {
        trailingScheduled = false
        lastScroll = now
    }

    /// A programmatic scroll during a live scroll gesture moves the content
    /// out from under the gesture, which reads as the view jumping back. The
    /// pin stays set, so the next update after the gesture ends follows the
    /// stream again.
    static func shouldAutoScroll(isPinnedToBottom: Bool, isUserScrolling: Bool) -> Bool {
        isPinnedToBottom && !isUserScrolling
    }
}

/// Holds the throttle for the panel's view. A class so that recording a
/// scroll on every token does not write view state, which would invalidate
/// the panel on every token by itself.
@MainActor
final class TranscriptScrollThrottleBox {
    var throttle = TranscriptScrollThrottle()
}
