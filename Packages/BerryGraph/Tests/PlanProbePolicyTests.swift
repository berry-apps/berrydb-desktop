import BerryCore
import BerryDriverKit
import Foundation
import Testing

@testable import BerryGraph

@Suite("Plan probe policy")
struct PlanProbePolicyTests {
    /// A saved, non-production profile with nothing held on its
    /// connection: the one case where a probe runs.
    private func input(
        driver: DriverID = .postgres,
        profileID: UUID? = UUID(),
        isProduction: Bool = false,
        explainSupported: Bool = true,
        sessionState: SessionStateTracker.State = SessionStateTracker.State(),
        manualTransactionActive: Bool = false
    ) -> ProbeInput {
        ProbeInput(
            driver: driver, profileID: profileID, isProduction: isProduction, explainSupported: explainSupported,
            sessionState: sessionState, manualTransactionActive: manualTransactionActive
        )
    }

    @Test func runsOnAnIdleSavedProfile() {
        #expect(PlanProbePolicy.decide(input()) == .run)
    }

    @Test func skipsProductionProfile() {
        #expect(PlanProbePolicy.decide(input(isProduction: true)) == .skip(.production))
    }

    @Test func skipsQuickOpenWithoutProfile() {
        #expect(PlanProbePolicy.decide(input(profileID: nil)) == .skip(.noProfile))
    }

    @Test func skipsWhenTransactionIsOpen() {
        let state = SessionStateTracker.State(hasOpenTransaction: true)
        #expect(PlanProbePolicy.decide(input(sessionState: state)) == .skip(.sessionHoldsHiddenState))
    }

    @Test func skipsWhenAutocommitIsOff() {
        let state = SessionStateTracker.State(isAutocommitOff: true)
        #expect(PlanProbePolicy.decide(input(sessionState: state)) == .skip(.sessionHoldsHiddenState))
    }

    @Test func skipsWhenSessionHoldsLocalState() {
        let state = SessionStateTracker.State(hasSessionLocalState: true)
        #expect(PlanProbePolicy.decide(input(sessionState: state)) == .skip(.sessionHoldsHiddenState))
    }

    @Test func skipsWhenManualTransactionActive() {
        #expect(PlanProbePolicy.decide(input(manualTransactionActive: true)) == .skip(.sessionHoldsHiddenState))
    }

    @Test func skipsWhenExplainUnsupported() {
        #expect(PlanProbePolicy.decide(input(explainSupported: false)) == .skip(.planUnsupported))
    }

    /// SQL Server gives plans as XML, which `QueryPlanParser` does not read.
    /// The reason lasts, so a Daily Review does not retry on every refresh.
    @Test func skipsSQLServerUntilPlanParserExists() {
        let state = SessionStateTracker.State(hasOpenTransaction: true)
        #expect(PlanProbePolicy.decide(input(driver: .sqlserver)) == .skip(.engineDeferred))
        #expect(PlanProbePolicy.decide(input(driver: .sqlserver, sessionState: state)) == .skip(.engineDeferred))
    }

    /// Stored with each digest.
    @Test func theRawValuesOfTheReasonsAreFixed() {
        #expect(ProbeSkipReason.allCases.map(\.rawValue) == [
            "noProfile", "production", "planUnsupported", "engineDeferred", "sessionHoldsHiddenState",
            "sideConnectionUnavailable",
        ])
    }

    /// A Daily Review stores a partial digest for a lasting reason and
    /// nothing for a transient one, so a production session inside a
    /// transaction must report the lasting reason.
    @Test func lastingReasonWinsOverAnOpenTransaction() {
        let state = SessionStateTracker.State(hasOpenTransaction: true)
        let decision = PlanProbePolicy.decide(input(isProduction: true, sessionState: state))
        #expect(decision == .skip(.production))
    }

    /// A network that comes back or a transaction that ends lets the same
    /// session be probed later.
    @Test func whatCanPassByItselfIsTransient() {
        let transient = ProbeSkipReason.allCases.filter(\.isTransient)
        #expect(transient == [.sessionHoldsHiddenState, .sideConnectionUnavailable])
    }
}
