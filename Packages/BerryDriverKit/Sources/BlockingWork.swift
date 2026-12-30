import Dispatch

extension DispatchQueue {
    /// What `work` returns, which runs on this queue and may block there. The
    /// threads that all tasks share are one per core, so a call that waits in
    /// a C library or in the system does not belong on them. A cancelled
    /// caller waits for the end of `work` too.
    package func answer<Value: Sendable>(to work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            self.async { continuation.resume(with: Result { try work() }) }
        }
    }
}
