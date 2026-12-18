import BerryCore
import Foundation
import Testing

@testable import BerryGraph

@Suite("Plan probe policy")
struct PlanProbePolicyTests {
    /// A saved, non-production profile with nothing held on its
    /// connection: the one case where a probe runs.
    private func input(
        profileID: UUID? = UUID(),
        isProduction: Bool = false,
        explainSupported: Bool = true,
        sessionState: SessionStateTracker.State = SessionStateTracker.State(),
        manualTransactionActive: Bool = false
    ) -> ProbeInput {
        ProbeInput(
            profileID: profileID, isProduction: isProduction, explainSupported: explainSupported,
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

    /// A Daily Review stores a partial digest for a lasting reason and
    /// nothing for a transient one, so a production session inside a
    /// transaction must report the lasting reason.
    @Test func lastingReasonWinsOverAnOpenTransaction() {
        let state = SessionStateTracker.State(hasOpenTransaction: true)
        let decision = PlanProbePolicy.decide(input(isProduction: true, sessionState: state))
        #expect(decision == .skip(.production))
    }

    @Test func onlyHiddenSessionStateIsTransient() {
        let transient = ProbeSkipReason.allCases.filter(\.isTransient)
        #expect(transient == [.sessionHoldsHiddenState])
    }
}
