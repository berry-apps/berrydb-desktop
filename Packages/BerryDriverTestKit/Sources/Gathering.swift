import Foundation

/// Calls that are all to be under way at once, each on a thread that it
/// blocks. `crowd` of them can only meet when they do not run on the threads
/// of the shared cooperative pool, since that has no more than one per core.
///
/// The threads that wait also end the wait. A task could not: while they fill
/// the pool, none gets to look at a time limit.
public final class Gathering: @unchecked Sendable {
    public static let crowd = ProcessInfo.processInfo.activeProcessorCount + 2

    private let condition = NSCondition()
    private var missing = Gathering.crowd
    private var end: Date?
    private var answer: Bool?

    public init() {}

    /// Whether everybody came, nil while that is open.
    public var hasMet: Bool? { condition.withLock { answer } }

    /// Blocks the thread until `crowd` calls are here. False when they have
    /// not come 150 seconds after the first one, and then for every later call
    /// at once. A task can start 104 seconds late on the CI runner, and
    /// `hangLimit`, where both numbers are explained, has to come after this.
    public func arrive() -> Bool {
        condition.withLock {
            guard answer == nil else { return answer == true }
            missing -= 1
            if missing == 0 { settle(true) }
            let last = end ?? Date(timeIntervalSinceNow: 150)
            end = last
            while answer == nil {
                if !condition.wait(until: last), answer == nil { settle(false) }
            }
            return answer == true
        }
    }

    private func settle(_ hasMet: Bool) {
        answer = hasMet
        condition.broadcast()
    }
}
