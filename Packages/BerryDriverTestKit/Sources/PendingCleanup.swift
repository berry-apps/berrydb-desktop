import Foundation

/// The cleanup a test leaves running when it ends, since `defer` cannot
/// await. Tests of a serialized suite that create tables of the same names
/// wait for it before they start: a DROP sent late by one test otherwise
/// removes the table the next one has just created.
public final class PendingCleanup: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [Task<Void, Never>] = []

    public init() {}

    public func track(_ task: Task<Void, Never>) {
        lock.withLock { tasks.append(task) }
    }

    /// Returns once everything tracked so far has ended. Throws when that
    /// takes longer than `hangLimit`, so a DROP that is never answered fails
    /// the next test instead of stalling the run.
    public func finish() async throws {
        let pending = lock.withLock {
            defer { tasks = [] }
            return tasks
        }
        try await within {
            for task in pending { await task.value }
        }
    }
}
