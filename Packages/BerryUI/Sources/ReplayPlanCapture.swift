import BerryCore
import BerryDriverKit
import BerryStore
import Foundation

/// The plan that Save for Replay stores with a run, or why there is none. A
/// plan that cannot be had never keeps the run from being stored.
enum ReplayPlanCapture: Sendable, Equatable {
    case plan(String, kind: ReplayPlanKind)
    /// The text completes "saved without a plan: …".
    case unavailable(String)

    /// How long the user waits for the plan before the run is stored without
    /// one.
    static let bound: Duration = .seconds(30)
    /// Measuring runs the statement again, so it is left out after a run that
    /// took longer than this many milliseconds.
    static let longestRepeatedRun = 10_000.0

    /// `KeptPlan.stored`.
    var text: String? {
        guard case .plan(let text, _) = self else { return nil }
        return text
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
                let version = await router.serverVersion(of: session)
                var kept = KeptPlan(plan, of: sql, on: session, version: version, takenAt: Date())
                // The plan is of the text that ran, with its row limit.
                kept?.addedRowLimit = QueryService.limited(
                    sql, dialect: session.dialect, driver: session.config.driver, limit: rowLimit
                ).addedLimit
                return stored(kept, kind: kind)
            } catch {
                return .unavailable(reason(for: error))
            }
        }
        return captured ?? .unavailable(L("the plan took too long"))
    }

    private static func stored(_ plan: KeptPlan?, kind: PlanKind) -> ReplayPlanCapture {
        guard let plan, plan.hasText else { return .unavailable(L("the server sent no plan")) }
        guard let text = plan.stored else { return .unavailable(L("the plan is too large to keep")) }
        return .plan(text, kind: kind == .actual ? .actual : .estimated)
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

extension KeptPlan {
    /// The plan that `session` gave. Nil for an engine whose plans are not
    /// read.
    init?(_ plan: RawPlan, of statement: String, on session: Session, version: String?, takenAt: Date) {
        guard let engine = Engine(session.config.driver, version: version) else { return nil }
        let announced = (session.connection as? any CurrentDatabaseAnnouncing)?.announcedDatabase ?? session.config.database
        let file = session.config.filePath.map { ($0 as NSString).lastPathComponent }
        self.init(
            plan, engine: engine, statement: statement, serverVersion: version, database: announced ?? file, takenAt: takenAt
        )
    }
}
