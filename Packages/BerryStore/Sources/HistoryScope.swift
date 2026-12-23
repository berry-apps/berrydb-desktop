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
