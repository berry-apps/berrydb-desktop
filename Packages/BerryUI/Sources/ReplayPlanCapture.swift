import BerryCore
import BerryDriverKit
import BerryStore
import Foundation

/// The plan that Save for Replay stores with a run, or why there is none. A
/// plan that cannot be had never keeps the run from being stored.
enum ReplayPlanCapture: Sendable, Equatable {
    case plan(json: String, kind: ReplayPlanKind)
    /// The text completes "saved without a plan: …".
    case unavailable(String)

    /// How long the user waits for the plan before the run is stored without
    /// one.
    static let bound: Duration = .seconds(30)
    /// Measuring runs the statement again, so it is left out after a run that
    /// took longer than this many milliseconds.
    static let longestRepeatedRun = 10_000.0
    /// In bytes of JSON. SQL Server's XML of a large batch goes on for
    /// megabytes, and a plan cut short cannot be read.
    static let largestPlan = 1 << 20

    var json: String? {
        guard case .plan(let json, _) = self else { return nil }
        return json
    }

    var kind: ReplayPlanKind? {
        guard case .plan(_, let kind) = self else { return nil }
        return kind
    }

    var status: ReplayPlanStatus {
        switch self {
        case .plan(_, .actual): .actual
        case .plan(_, .estimated): .estimated
        case .unavailable(let reason): .unavailable(reason)
        }
    }

    /// The plan of `sql`, which ran on `session` in `durationMS` with the
    /// automatic row limit `rowLimit`. A plan repeats literals of its
    /// statement, so one is not asked for when `sql` holds a password.
    static func plan(
        of sql: String, holdsPassword: Bool, durationMS: Double, rowLimit: Int?,
        on session: Session?, through router: PlanRouter, within bound: Duration
    ) async -> ReplayPlanCapture {
        guard !holdsPassword else { return .unavailable(L("the statement holds a password")) }
        guard let session else { return .unavailable(L("the connection is closed")) }
        let mayMeasure = durationMS <= longestRepeatedRun
        let captured = await boundedAnswer(within: bound) { () -> ReplayPlanCapture in
            do {
                let (plan, kind) = try await router.captureAside(
                    of: sql, rowLimit: rowLimit, mayMeasure: mayMeasure, on: session
                )
                return stored(plan, kind: kind)
            } catch {
                return .unavailable(reason(for: error))
            }
        }
        return captured ?? .unavailable(L("the plan took too long"))
    }

    private static func stored(_ plan: RawPlan, kind: PlanKind) -> ReplayPlanCapture {
        guard let nodes = PlanNode.kept(from: plan), let json = PlanNode.jsonString(of: nodes) else {
            return .unavailable(L("the server sent no plan"))
        }
        guard json.utf8.count <= largestPlan else { return .unavailable(L("the plan is too large to keep")) }
        return switch kind {
        case .actual: .plan(json: json, kind: .actual)
        case .estimated: .plan(json: json, kind: .estimated)
        }
    }

    private static func reason(for error: any Error) -> String {
        switch error {
        case SidePlanRefused.sessionState: L("a transaction or session setting is open on the connection")
        case SidePlanRefused.noConnection: L("no separate connection is available for query plans")
        case SidePlanRefused.statement:
            L("this statement cannot be planned on a separate connection without the risk of a change")
        case is CancellationError, DriverError.cancelled: L("the plan was stopped before it was ready")
        default: error.localizedDescription
        }
    }
}
