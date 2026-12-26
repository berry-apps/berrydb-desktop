import Foundation
import Testing

@testable import BerryAI

/// Joining deltas may change how many events there are, never what they say
/// or in which order.
@Suite("Delta coalescer")
struct DeltaCoalescerTests {
    /// Collects what comes out, and ends a window only when told to.
    private final class Harness: @unchecked Sendable {
        private let lock = NSLock()
        private var _events: [AIStreamEvent] = []
        private var windows: [@Sendable () -> Void] = []
        private(set) var coalescer: DeltaCoalescer!

        init() {
            coalescer = DeltaCoalescer(
                timer: { [unowned self] ended in lock.withLock { windows.append(ended) } },
                emit: { [unowned self] event in lock.withLock { _events.append(event) } }
            )
        }

        var events: [AIStreamEvent] { lock.withLock { _events } }
        var openWindows: Int { lock.withLock { windows.count } }

        func endWindow() {
            let ended = lock.withLock { windows.isEmpty ? nil : windows.removeFirst() }
            ended?()
        }
    }

    private func delta(_ text: String, thread: String = "root", round: Int = 0, segment: String = "a") -> AIStreamEvent {
        AIStreamEvent(threadID: thread, event: .delta(AIEventDelta(
            text: text, round: round, segmentID: segment, provisional: true
        )))
    }

    /// Joins every run of deltas that belong together: the one form that all
    /// ways of splitting a stream share.
    private func joined(_ events: [AIStreamEvent]) -> [AIStreamEvent] {
        var result: [AIStreamEvent] = []
        for event in events {
            if case let .delta(next) = event.event, let last = result.last, last.threadID == event.threadID,
               case let .delta(previous) = last.event, previous.round == next.round, previous.segmentID == next.segmentID {
                result[result.count - 1] = delta(
                    previous.text + next.text, thread: event.threadID ?? "", round: next.round ?? 0,
                    segment: next.segmentID ?? ""
                )
            } else {
                result.append(event)
            }
        }
        return result
    }

    @Test func deltaCoalescerPreservesTextAndOrder() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<50 {
            let harness = Harness()
            var sent: [AIStreamEvent] = []
            for index in 0..<200 {
                let event = switch Int.random(in: 0..<20, using: &generator) {
                case 0: AIStreamEvent(threadID: "root", event: .progressNote("note \(index)"))
                case 1: AIStreamEvent(threadID: "root", event: .reasoning("thought"))
                case 2: delta("s\(index) ", thread: "root-sub1")
                case 3: delta("r\(index) ", round: index, segment: "b\(index)")
                default: delta("\(index) ")
                }
                sent.append(event)
                harness.coalescer.add(event)
                if Int.random(in: 0..<6, using: &generator) == 0 { harness.endWindow() }
            }
            harness.coalescer.flush()

            #expect(joined(harness.events) == joined(sent))
            #expect(harness.events.count < sent.count)
        }
    }

    @Test func deltaCoalescerFlushesOnKindChange() {
        let harness = Harness()
        let complete = AIStreamEvent(threadID: "root", event: .complete(totalTokens: 1))
        harness.coalescer.add(delta("a"))
        harness.coalescer.add(delta("b"))
        harness.coalescer.add(delta("c"))
        #expect(harness.events == [delta("a")], "the first goes out at once, the others wait")

        harness.coalescer.add(complete)

        #expect(harness.events == [delta("a"), delta("bc"), complete])
    }

    @Test func anotherThreadOrSegmentIsNotJoined() {
        let harness = Harness()
        for event in [delta("a"), delta("b"), delta("c", thread: "root-sub1"), delta("d", segment: "b")] {
            harness.coalescer.add(event)
        }
        harness.coalescer.flush()
        #expect(harness.events == [delta("a"), delta("b"), delta("c", thread: "root-sub1"), delta("d", segment: "b")])
    }

    /// While text keeps coming, one window follows the other. After a quiet
    /// one, a delta goes out at once again.
    @Test func aWindowSendsWhatItHeldAndAQuietOneCloses() {
        let harness = Harness()
        harness.coalescer.add(delta("a"))
        harness.coalescer.add(delta("b"))
        harness.endWindow()
        #expect(harness.events == [delta("a"), delta("b")])
        #expect(harness.openWindows == 1)

        harness.endWindow()
        #expect(harness.openWindows == 0)
        harness.coalescer.add(delta("c"))
        #expect(harness.events.last == delta("c"))
    }

    @Test func aLongTextIsNotHeldUntilTheWindowEnds() {
        let harness = Harness()
        let long = String(repeating: "x", count: 8 * 1_024)
        harness.coalescer.add(delta("a"))
        harness.coalescer.add(delta(long))
        #expect(harness.events == [delta("a"), delta(long)])
    }

    @Test func sseEventIsDecodedOnce() {
        var parses = 0
        let raw = SSERawEvent(event: "message.delta", data: #"{"text":"hi","round":2,"segment_id":"s","thread_id":"t1"}"#)
        let event = AIStreamEvent.decode(raw) { data in
            parses += 1
            return AIEvent.parseObject(data)
        }
        #expect(parses == 1)
        #expect(event == AIStreamEvent(threadID: "t1", event: .delta(AIEventDelta(text: "hi", round: 2, segmentID: "s"))))
    }
}
