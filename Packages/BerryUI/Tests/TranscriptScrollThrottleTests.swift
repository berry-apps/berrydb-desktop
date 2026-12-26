import Foundation
import Testing

@testable import BerryUI

/// Every streamed token used to queue its own `scrollTo`, while the message
/// it scrolled to only re-renders on a 100 ms throttle. The panel now scrolls
/// at most once per interval, with one trailing scroll so the last token of a
/// burst still lands at the bottom.
@Suite("Transcript scroll throttle")
struct TranscriptScrollThrottleTests {
    @Test func theFirstRequestScrollsAtOnce() {
        var throttle = TranscriptScrollThrottle()
        #expect(throttle.request(at: 10) == .now)
    }

    @Test func requestsInsideTheIntervalShareOneTrailingScroll() {
        var throttle = TranscriptScrollThrottle()
        #expect(throttle.request(at: 10) == .now)
        guard case let .after(delay) = throttle.request(at: 10.03) else {
            Issue.record("expected a trailing scroll")
            return
        }
        #expect(abs(delay - 0.07) < 1e-9)
        #expect(throttle.request(at: 10.05) == .alreadyScheduled)
        #expect(throttle.request(at: 10.09) == .alreadyScheduled)
    }

    @Test func theIntervalRestartsFromTheTrailingScroll() {
        var throttle = TranscriptScrollThrottle()
        _ = throttle.request(at: 10)
        _ = throttle.request(at: 10.03)
        throttle.trailingScrollFired(at: 10.1)
        guard case .after = throttle.request(at: 10.15) else {
            Issue.record("a request right after the trailing scroll must wait")
            return
        }
    }

    @Test func aRequestAfterTheIntervalScrollsAtOnce() {
        var throttle = TranscriptScrollThrottle()
        _ = throttle.request(at: 10)
        #expect(throttle.request(at: 10.2) == .now)
    }

    /// Scrolling to the bottom while a live scroll gesture is in progress
    /// fights the gesture: the view jumps back under the reader's fingers.
    @Test func noAutomaticScrollDuringALiveScrollOrWhenUnpinned() {
        #expect(TranscriptScrollThrottle.shouldAutoScroll(isPinnedToBottom: true, isUserScrolling: false))
        #expect(!TranscriptScrollThrottle.shouldAutoScroll(isPinnedToBottom: true, isUserScrolling: true))
        #expect(!TranscriptScrollThrottle.shouldAutoScroll(isPinnedToBottom: false, isUserScrolling: false))
    }
}
