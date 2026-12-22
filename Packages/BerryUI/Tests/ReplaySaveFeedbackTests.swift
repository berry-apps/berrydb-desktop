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
    private func snapshot(_ durationMS: Double) -> QueryReplaySnapshotRecord {
        QueryReplaySnapshotRecord(
            profileID: UUID(), queryHash: "hash", sql: "SELECT 1", ts: Date(), durationMS: durationMS
        )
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
            .notSaved(.snapshotResult), .failed(message: "disk full"),
        ].compactMap { ReplaySaveFeedback($0).message }

        #expect(Set(messages).count == 5)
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
