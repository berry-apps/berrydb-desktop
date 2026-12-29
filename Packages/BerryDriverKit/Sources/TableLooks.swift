import Synchronization

/// How many tables one reading of a server may still ask for one by one, where
/// the catalog does not answer for all of them at once. Whoever reads a
/// database in parts passes the same one with each part, so the number of
/// statements does not grow with the number of tables.
public final class TableLooks: Sendable {
    public static let most = 50

    private let left: Mutex<Int>

    public init(_ most: Int = TableLooks.most) { left = Mutex(most) }

    /// Takes up to `count` of them and returns how many there were.
    public func take(_ count: Int) -> Int {
        left.withLock { left in
            let taken = min(max(count, 0), left)
            left -= taken
            return taken
        }
    }
}
