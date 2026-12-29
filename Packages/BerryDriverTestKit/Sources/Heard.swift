import Synchronization

/// The texts that a test was told while it ran, such as the statements that
/// the listener of `StatementText` hears from the drivers.
public final class Heard: Sendable {
    private let all = Mutex<[String]>([])

    public init() {}

    public var texts: [String] { all.withLock { $0 } }
    public func add(_ text: String) { all.withLock { $0.append(text) } }
}
