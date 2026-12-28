import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryUI

@MainActor
@Suite("Work off the main actor")
struct OffMainActorTests {
    @Test func theWorkLeavesTheMainThreadAndItsErrorComesBack() async throws {
        let isOnMainThread = try await offMainActor { Thread.isMainThread }
        #expect(!isOnMainThread)
        await #expect(throws: CocoaError.self) {
            try await offMainActor { () throws -> Int in throw CocoaError(.fileWriteNoPermission) }
        }
    }

    @Test func theWorkEndsWithTheTaskThatWaits() async {
        let (started, begin) = AsyncStream<Void>.makeStream()
        let waiting = Task {
            try await offMainActor {
                begin.yield()
                // Ends by itself when nobody cancels it, and then without
                // the error that is expected below.
                let deadline = ContinuousClock.now + hangLimit
                while !Task.isCancelled, ContinuousClock.now < deadline { usleep(1_000) }
                try Task.checkCancellation()
            }
        }
        for await _ in started { break }
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
    }
}
