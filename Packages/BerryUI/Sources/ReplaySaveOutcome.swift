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
    /// A plan repeats the values of its statement.
    case password
    /// The plan repeats the values of the parameters, which are not stored.
    case parameterValues
    /// The plan is too large to keep.
    case tooLarge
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
    /// The button's tooltip: why nothing was stored, or how the stored run
    /// compares with the previous snapshot of the same query and what became
    /// of its plan.
    let help: String

    /// What the button does, shown before a save.
    static var defaultHelp: String { L("Save this run for later comparison") }

    init(_ outcome: ReplaySaveOutcome) {
        switch outcome {
        case let .saved(comparison, plan):
            showsCheckmark = true
            message = nil
            self.comparison = comparison
            help = Self.help(for: comparison, plan: plan)
        case let .notSaved(reason):
            showsCheckmark = false
            let text = Self.message(for: reason)
            message = text
            comparison = nil
            help = text
        case let .failed(failure):
            showsCheckmark = false
            let text = L("Not saved: \(failure)")
            message = text
            comparison = nil
            help = text
        }
    }

    private static func help(
        for comparison: QueryReplayComparator.Comparison?, plan: ReplayPlanStatus
    ) -> String {
        let run = comparison.map(times) ?? defaultHelp
        if case .unavailable(let reason) = plan { return "\(run); \(L("saved without a plan: \(reason)"))" }
        return comparison?.plans == .notComparable ? "\(run); \(L("plans not comparable"))" : run
    }

    private static func times(_ comparison: QueryReplayComparator.Comparison) -> String {
        let laterMS = Int(comparison.later.durationMS.rounded())
        let earlierMS = Int(comparison.earlier.durationMS.rounded())
        guard let percent = comparison.percentChange else {
            return "\(laterMS)ms (\(L("was")) \(earlierMS)ms)"
        }
        let direction = comparison.improved ? L("faster") : L("slower")
        return "\(laterMS)ms (\(L("was")) \(earlierMS)ms, \(Int(abs(percent).rounded()))% \(direction))"
    }

    private static func message(for reason: ReplayNotSavedReason) -> String {
        switch reason {
        case .featureUnavailable: L("Not saved: this license does not include Intelligence.")
        case .noProfile: L("Not saved: Replay needs a saved connection.")
        case .noStore: L("Not saved: BerryDB could not open its data store.")
        case .snapshotResult: L("Not saved: this result was not run in this tab.")
        case .password: L("Not saved: the statement holds a password.")
        case .parameterValues: L("Not saved: the plan contains the values of the parameters.")
        case .tooLarge: L("Not saved: the plan is too large to keep.")
        }
    }
}
