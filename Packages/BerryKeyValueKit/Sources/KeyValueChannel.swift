/// One connection to the server that is used by one part of the app alone, so
/// that a chosen database, an open transaction or a command that waits does
/// not touch the reads of another.
public protocol KeyValueChannel: Sendable {
    /// The reply, which is `.error` for a command the server refused. Throws
    /// a `KeyValueConnectionError` when there is none.
    ///
    /// - Parameter waits: the server may answer only once something happens
    ///   elsewhere.
    func send(_ arguments: [KeyValueBytes], waits: Bool) async throws -> KeyValueReply
    /// Ends a command that is under way with `KeyValueConnectionError.lost`.
    func close()
}
