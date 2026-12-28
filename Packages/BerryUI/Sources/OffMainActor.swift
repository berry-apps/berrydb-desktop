/// Runs `work` off the main actor, and cancels it with the task that waits.
/// `Task.detached` alone goes on when that task is cancelled.
public func offMainActor<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
    let running = Task.detached(priority: .userInitiated) { try work() }
    return try await withTaskCancellationHandler { try await running.value } onCancel: { running.cancel() }
}
