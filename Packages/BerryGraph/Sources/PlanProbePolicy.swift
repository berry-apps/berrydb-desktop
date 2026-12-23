import BerryCore
import BerryDriverKit
import Foundation

/// Why the workload's plan probes were not sent to the database.
///
/// Stored with a Daily Review digest, so the raw values are persisted and
/// must not change.
public enum ProbeSkipReason: String, Codable, Sendable, CaseIterable {
    /// A quick-open session: the history the workload is read from is not
    /// scoped to this database, so its statements may belong to another one.
    case noProfile
    /// Probes put load on a production server the user did not ask for.
    case production
    /// The driver has no EXPLAIN this app can send.
    case planUnsupported
    /// The engine gives plans in a form the Query Analyzer does not read yet:
    /// SQL Server's XML. Probes would only cost the server work.
    case engineDeferred
    /// The session's connection holds an open transaction or other state.
    /// A probe runs on that connection, so it would run inside the user's
    /// transaction. On PostgreSQL an error inside a transaction block puts
    /// it in an aborted state, and the user's COMMIT then rolls back
    /// (https://www.postgresql.org/docs/current/tutorial-transactions.html).
    case sessionHoldsHiddenState

    /// Whether the same session can pass the policy later without the user
    /// changing its profile. A transaction ends with COMMIT or ROLLBACK;
    /// session state such as a temporary table or a changed search path
    /// lasts until the session reconnects. A production label or a missing
    /// capability never changes for the session.
    public var isTransient: Bool {
        switch self {
        case .sessionHoldsHiddenState: true
        case .noProfile, .production, .planUnsupported, .engineDeferred: false
        }
    }
}

public enum ProbeDecision: Sendable, Equatable {
    case run
    case skip(ProbeSkipReason)
}

/// What the policy needs to know about a session, read at the moment a probe
/// is about to be sent.
public struct ProbeInput: Sendable, Equatable {
    public var driver: DriverID
    public var profileID: UUID?
    public var isProduction: Bool
    public var explainSupported: Bool
    public var sessionState: SessionStateTracker.State
    /// The workspace's transaction toolbar holds a transaction open.
    public var manualTransactionActive: Bool

    public init(
        driver: DriverID,
        profileID: UUID?,
        isProduction: Bool,
        explainSupported: Bool,
        sessionState: SessionStateTracker.State,
        manualTransactionActive: Bool
    ) {
        self.driver = driver
        self.profileID = profileID
        self.isProduction = isProduction
        self.explainSupported = explainSupported
        self.sessionState = sessionState
        self.manualTransactionActive = manualTransactionActive
    }
}

/// Decides whether the Query Analyzer may send a plan probe to the database.
///
/// Probes run without any user action (Daily Review runs on every schema
/// refresh) and on the session's own connection, so they are sent only when
/// nothing the user holds on that connection can be disturbed.
///
/// Reasons that last are checked before the transient one, so a session that
/// is both on production and inside a transaction reports `production`: a
/// Daily Review then stores its partial digest instead of retrying on every
/// refresh for a probe that can never run.
///
/// The session state comes from `SessionStateTracker`, which learns from
/// statements that succeeded and, on libSQL and SQL Server, from the
/// transaction state the server reports after a failure. On the other engines
/// a batch that fails after opening a transaction can leave it open without
/// the tracker seeing it, and a probe would then run inside that transaction.
public enum PlanProbePolicy {
    /// Whether `QueryPlanParser` finds anything in the plans of `driver`.
    static func canRead(plansOf driver: DriverID) -> Bool { driver != .sqlserver }

    public static func decide(_ input: ProbeInput) -> ProbeDecision {
        if input.profileID == nil { return .skip(.noProfile) }
        if input.isProduction { return .skip(.production) }
        if !input.explainSupported { return .skip(.planUnsupported) }
        if !canRead(plansOf: input.driver) { return .skip(.engineDeferred) }
        if input.manualTransactionActive || input.sessionState.isHiddenFromOtherConnections {
            return .skip(.sessionHoldsHiddenState)
        }
        return .run
    }
}
