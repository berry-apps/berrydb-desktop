import BerryGraph
import Foundation

/// What "Save for Replay" did. A bare optional comparison could not tell a
/// first save from a save that never happened, so the button confirmed both.
public enum ReplaySaveOutcome: Sendable, Equatable {
    /// The snapshot is in the store. `comparison` is nil on the first save
    /// of a query.
    case saved(comparison: QueryReplayComparator.Comparison?, plan: ReplayPlanStatus)
    /// Nothing was written, for a reason that is not an error.
    case notSaved(ReplayNotSavedReason)
    /// The store refused the read or the write; `message` is its error.
    case failed(message: String)
}

public enum ReplayNotSavedReason: Sendable, Equatable {
    /// The licence does not include the Intelligence features.
    case featureUnavailable
    /// The connection was opened without a saved profile, and snapshots are
    /// kept per profile.
    case noProfile
    /// The app's store did not open.
    case noStore
    /// The result was loaded from a stored snapshot, so no run was measured
    /// here.
    case snapshotResult
}

/// The plan stored with a snapshot. `actual` is a plan measured while the
/// statement ran; `estimated` is the planner's forecast.
public enum ReplayPlanStatus: Sendable, Equatable {
    case actual
    case estimated
    /// No plan was stored; the text says why.
    case unavailable(String)
}

/// What the Save for Replay button shows after a save.
struct ReplaySaveFeedback: Equatable {
    /// The check mark confirms a stored snapshot and nothing else.
    let showsCheckmark: Bool
    /// Why nothing was stored; nil after a save.
    let message: String?
    let comparison: QueryReplayComparator.Comparison?

    init(_ outcome: ReplaySaveOutcome) {
        switch outcome {
        case let .saved(comparison, _):
            showsCheckmark = true
            message = nil
            self.comparison = comparison
        case let .notSaved(reason):
            showsCheckmark = false
            message = Self.message(for: reason)
            comparison = nil
        case let .failed(failure):
            showsCheckmark = false
            message = L("Not saved: \(failure)")
            comparison = nil
        }
    }

    private static func message(for reason: ReplayNotSavedReason) -> String {
        switch reason {
        case .featureUnavailable: L("Not saved: this license does not include Intelligence.")
        case .noProfile: L("Not saved: Replay needs a saved connection.")
        case .noStore: L("Not saved: BerryDB could not open its data store.")
        case .snapshotResult: L("Not saved: this result was not run in this tab.")
        }
    }
}
