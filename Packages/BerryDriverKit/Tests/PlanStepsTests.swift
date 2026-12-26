import Foundation
import Testing

@testable import BerryDriverKit

/// The order `PlanSteps.run` keeps, and what the user is told when no plan
/// comes of it.
@Suite("Plan steps")
struct PlanStepsTests {
    private struct Refused: Error {}

    private let steps = PlanSteps(
        setup: ["on 1", "on 2"], plan: "plan", cleanup: ["off 1", "off 2"], format: .sqlServerShowplanXML
    )

    /// What was sent, and what came of it, when the batches in `failing` are
    /// refused.
    private func run(failing: Set<String>) -> (sent: [String], outcome: Result<String, any Error>) {
        var sent: [String] = []
        func send(_ batch: String) throws {
            sent.append(batch)
            if failing.contains(batch) { throw Refused() }
        }
        let outcome = Result {
            try steps.run(
                command: { try send($0) },
                query: { statement in
                    try send(statement)
                    return "the plan"
                }
            )
        }
        return (sent, outcome)
    }

    @Test func eachBatchIsSentOnce() throws {
        let (sent, outcome) = run(failing: [])
        #expect(sent == ["on 1", "on 2", "plan", "off 1", "off 2"])
        #expect(try outcome.get() == "the plan")
    }

    @Test func aFailedSetupStopsBeforeThePlan() {
        let (sent, outcome) = run(failing: ["on 1"])
        #expect(sent == ["on 1", "off 1", "off 2"])
        #expect(throws: PlanSetupFailed.self) { try outcome.get() }
    }

    /// Every cleanup is tried, since each may switch something else back.
    @Test(arguments: [["off 1"], ["on 2", "off 1"], ["plan", "off 2"]])
    func aFailedCleanupIsWhatIsReported(failing: [String]) {
        let (sent, outcome) = run(failing: Set(failing))
        #expect(sent.suffix(2) == ["off 1", "off 2"])
        #expect(throws: PlanCleanupFailed.self) { try outcome.get() }
    }

    @Test(arguments: ["en", "vi"])
    func everyReasonIsTranslated(language: String) throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/\(language).lproj/Localizable.strings")
        let strings = try #require(NSDictionary(contentsOf: file) as? [String: String])
        let keys = [
            "This database gives no query plans.",
            "This database gives no plan that runs the statement.",
            "Only one statement can be explained at a time. Select one statement, then explain it.",
            "This statement has no query plan. Explain a SELECT, INSERT, UPDATE or DELETE.",
            "Not explained. The statement calls another server, which may act on it while the plan is made.",
            "Not explained. This plan runs the statement, which is allowed only on a read-only connection.",
            "Not explained. On a read-only connection, MySQL and MariaDB make plans only for queries, and BerryDB cannot tell which query finds the rows of this statement. An INSERT of values has none.",
            "Not explained. This connection was opened before its read-only mode was turned on, so the server would not refuse a change. Reconnect, then explain again.",
            "Commit or roll back first, then explain.",
            "Run SET IMPLICIT_TRANSACTIONS OFF first, then explain.",
            "Not explained. This connection holds a temporary table, a cursor or a session setting that could be lost. Connect again, then explain.",
            "The server did not switch to showing plans, so the statement was not sent: %@",
            "This connection can no longer be used, because it may still show plans instead of running statements. Connect again. %@",
            "A plan needs the SHOWPLAN permission on this database. The statement was not run.",
            "The server sent no complete plan.",
        ]
        for key in keys {
            let text = try #require(strings[key], "\(key)")
            #expect((text == key) == (language == "en"), "\(key)")
        }
        let errors: [any Error] = [
            PlanRequestRefused.unsupported(.estimated), PlanRequestRefused.unsupported(.actual),
            PlanRequestRefused.notOneStatement, PlanRequestRefused.hasNoPlan, PlanRequestRefused.readsAnotherServer,
            PlanRequestRefused.wouldRunTheStatement, PlanRequestRefused.onlyWrites, PlanRequestRefused.needsReconnect,
            PlanRefusedOnSessionState.openTransaction,
            PlanRefusedOnSessionState.implicitTransactions, PlanRefusedOnSessionState.sessionLocalState,
            PlanSetupFailed(message: "%@"), PlanCleanupFailed(message: "%@"), PlanPermissionMissing(),
            PlanIncomplete(),
        ]
        // An error speaks the language the tests run in, either of the two.
        guard language == "vi" else { return }
        for (key, error) in zip(keys, errors) {
            #expect([key, strings[key]].contains(error.localizedDescription), "\(error)")
        }
    }
}
