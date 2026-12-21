import Foundation

/// A clock a test moves by hand, readable from any isolation. Tool
/// deadlines measured against it pass when a test says so, however long a
/// loaded machine takes to run the steps before.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date()

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        current = current.addingTimeInterval(seconds)
    }
}
