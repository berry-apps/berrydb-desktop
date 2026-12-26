import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Answer within a bound", .timeLimit(.minutes(5)))
struct FirstAnswerTests {
    @Test func aQuickAnswerIsReturned() async {
        #expect(await boundedAnswer(within: .seconds(600)) { 5 } == 5)
    }

    /// The work goes on after its cancellation, as a statement does that the
    /// server does not stop.
    @Test func workPastTheBoundIsCancelledAndNotWaitedFor() async throws {
        let gate = ROGate()
        let cancelled = ROGate()

        let value = await boundedAnswer(within: .milliseconds(20)) {
            await withTaskCancellationHandler {
                await gate.pass()
            } onCancel: {
                Task { await cancelled.open() }
            }
            return 5
        }

        #expect(value == nil)
        await cancelled.pass()
        await gate.open()
    }
}
