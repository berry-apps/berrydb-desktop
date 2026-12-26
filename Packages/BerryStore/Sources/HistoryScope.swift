import Foundation

/// Whose statements of the query history are meant. A caller names all of
/// them explicitly, so that a profile that is missing by the time of the call
/// does not turn into every profile.
public enum HistoryScope: Sendable, Equatable {
    case profile(UUID)
    /// Statements that ran on a connection without a saved profile.
    case unprofiled
    case all
}

/// The database whose statements of the query history are meant.
public struct HistoryDatabase: Sendable, Equatable {
    public let name: String
    /// Also the statements that do not say where they ran: those of a version
    /// before `databaseName`, and those that moved the connection.
    public let includesUnknown: Bool

    public init(_ name: String, includesUnknown: Bool) {
        self.name = name
        self.includesUnknown = includesUnknown
    }
}
