import BerryDriverTestKit

@testable import BerryCore

extension SessionGate {
    /// Waits until `count` pieces of work wait for their turn.
    func untilQueued(_ count: Int, within limit: Duration = hangLimit) async throws {
        try await until(limit) { self.queuedCount == count }
    }
}
