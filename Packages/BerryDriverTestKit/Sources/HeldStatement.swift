import Foundation

/// Keeps the statements of a `RecordedConnection` that contain one of some
/// texts, or every one when there are none, running until the test lets them
/// go. Its `hold` is the connection's.
public final class HeldStatement: @unchecked Sendable {
    private let lock = NSLock()
    private let texts: [String]
    private var isReleased = false

    public init(_ texts: String...) { self.texts = texts }

    /// Ends early when the statement's task is cancelled, as a driver's
    /// statement does.
    @Sendable public func hold(_ sql: String) async {
        guard texts.isEmpty || texts.contains(where: sql.contains) else { return }
        while !lock.withLock({ isReleased }), !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    public func release() { lock.withLock { isReleased = true } }
}
