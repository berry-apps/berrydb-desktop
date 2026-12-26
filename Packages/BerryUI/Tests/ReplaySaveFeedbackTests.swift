import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation
import Testing

@testable import BerryUI

/// What the Save for Replay button shows for each outcome of a save. The
/// check mark used to follow every press, a save that stored nothing
/// included.
@Suite("Save for Replay feedback")
struct ReplaySaveFeedbackTests {
    private func snapshot(_ durationMS: Double, plan kind: ReplayPlanKind? = nil) -> QueryReplaySnapshotRecord {
        QueryReplaySnapshotRecord(
            profileID: UUID(), queryHash: "hash", sql: "SELECT 1", ts: Date(), durationMS: durationMS,
            planJSON: kind == nil ? nil : "[]", planKind: kind
        )
    }

    private func help(
        earlier: ReplayPlanKind?, later: ReplayPlanKind?, plan: ReplayPlanStatus
    ) -> String {
        let comparison = QueryReplayComparator.compare(
            earlier: snapshot(420, plan: earlier), later: snapshot(63, plan: later)
        )
        return ReplaySaveFeedback(.saved(comparison: comparison, plan: plan)).help
    }

    @Test func plansOfDifferentKindsAreCalledNotComparable() {
        let times = "63ms (\(L("was")) 420ms, 85% \(L("faster")))"

        #expect(help(earlier: .actual, later: .estimated, plan: .estimated) == "\(times); \(L("plans not comparable"))")
        #expect(help(earlier: .actual, later: .actual, plan: .actual) == times)
        #expect(help(earlier: nil, later: .actual, plan: .actual) == times)
    }

    @Test func aSaveWithoutAPlanSaysWhy() {
        let reason = L("saved without a plan: \("disk busy")")
        let first = ReplaySaveFeedback(.saved(comparison: nil, plan: .unavailable("disk busy")))

        #expect(first.help == "\(ReplaySaveFeedback.defaultHelp); \(reason)")
        #expect(help(earlier: .actual, later: nil, plan: .unavailable("disk busy")).hasSuffix("; \(reason)"))
        #expect(ReplaySaveFeedback(.saved(comparison: nil, plan: .estimated)).help == ReplaySaveFeedback.defaultHelp)
        #expect(ReplaySaveFeedback(.failed(message: "disk full")).help == L("Not saved: \("disk full")"))
    }

    @Test(arguments: ["en", "vi"])
    func stringsAreTranslated(language: String) throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/\(language).lproj/Localizable.strings")
        let strings = try #require(NSDictionary(contentsOf: file) as? [String: String])
        for key in [
            "plans not comparable", "saved without a plan: %@", "the plan took too long",
            "the plan was stopped before it was ready", "the statement holds a password", "the server sent no plan",
            "the plan is too large to keep", "the connection is closed",
            "a transaction or session setting is open on the connection",
            "no separate connection is available for query plans",
            "this statement cannot be planned on a separate connection without the risk of a change",
        ] {
            let value = try #require(strings[key], "\(key)")
            #expect(value.contains("%@") == key.contains("%@"), "\(key)")
        }
    }

    /// The first save is still waiting for its plan.
    @MainActor
    @Test func aSecondPressDuringASaveSavesNothing() async throws {
        let buffer = ResultBuffer()
        buffer.consume(AsyncThrowingStream { continuation in
            continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: .milliseconds(1500))))
            continuation.finish()
        })
        await buffer.waitUntilFinished()
        let result = EditorResult(sql: "SELECT 1", buffer: buffer, origin: .run, sessionID: nil, rowLimit: 500)
        let document = EditorDocument(title: "Replay", text: "")

        let first = await document.saveForReplay(result, note: "before") { sql, durationMS, origin, rowLimit, _, note in
            #expect(note == "before")
            #expect(sql == "SELECT 1")
            #expect(durationMS == 1500)
            #expect(origin == .run)
            #expect(rowLimit == 500)
            #expect(document.savingForReplay == [result.id])
            let second = await document.saveForReplay(result) { _, _, _, _, _, _ in .failed(message: "saved twice") }
            #expect(second == nil)
            return .saved(comparison: nil, plan: .estimated)
        }

        #expect(first == .saved(comparison: nil, plan: .estimated))
        #expect(document.savingForReplay.isEmpty)
    }

    @Test func checkmarkShowsOnlyForASavedSnapshot() {
        let comparison = QueryReplayComparator.compare(earlier: snapshot(420), later: snapshot(63))
        let saved: [ReplaySaveOutcome] = [
            .saved(comparison: nil, plan: .unavailable("no plan")),
            .saved(comparison: comparison, plan: .estimated),
            .saved(comparison: comparison, plan: .actual),
        ]
        let notSaved: [ReplaySaveOutcome] = [
            .notSaved(.featureUnavailable), .notSaved(.noProfile), .notSaved(.noStore), .notSaved(.snapshotResult),
            .failed(message: "disk full"),
        ]

        for outcome in saved {
            let feedback = ReplaySaveFeedback(outcome)
            #expect(feedback.showsCheckmark, "\(outcome)")
            #expect(feedback.message == nil, "\(outcome)")
        }
        for outcome in notSaved {
            let feedback = ReplaySaveFeedback(outcome)
            #expect(!feedback.showsCheckmark, "\(outcome)")
            #expect(feedback.message?.isEmpty == false, "\(outcome)")
            #expect(feedback.comparison == nil, "\(outcome)")
        }
    }

    @Test func eachReasonHasItsOwnMessage() {
        let messages = [
            ReplaySaveOutcome.notSaved(.featureUnavailable), .notSaved(.noProfile), .notSaved(.noStore),
            .notSaved(.snapshotResult), .notSaved(.password), .notSaved(.tooLarge), .failed(message: "disk full"),
            .notSaved(.parameterValues),
        ].compactMap { ReplaySaveFeedback($0).message }

        #expect(Set(messages).count == 8)
    }

    @Test func failedSaveShowsTheStoreError() {
        let message = ReplaySaveFeedback(.failed(message: "disk full")).message

        #expect(message?.contains("disk full") == true)
    }

    @Test func savedFeedbackCarriesTheComparison() {
        let comparison = QueryReplayComparator.compare(earlier: snapshot(420), later: snapshot(63))

        #expect(ReplaySaveFeedback(.saved(comparison: comparison, plan: .estimated)).comparison == comparison)
        #expect(ReplaySaveFeedback(.saved(comparison: nil, plan: .estimated)).comparison == nil)
    }
}
