import BerryGraph
import Testing
@testable import BerryAI

@Suite("get_daily_review client tool")
struct GetDailyReviewToolExecutorTests {
    @MainActor
    @Test func generatesBeforeReadingAndReturnsFormattedSummary() async {
        var generateCalled = false
        let summary = DailyReviewSummary(
            criticalCount: 1, warningCount: 2, infoCount: 3,
            topInsightTitles: ["Missing primary key"]
        )
        let executor = GetDailyReviewToolExecutor(
            maybeGenerateDailyReview: {
                generateCalled = true
                return nil
            },
            latestDailyReview: { summary }
        )

        let outcome = await executor.execute(AIToolCall(id: "c1", name: "get_daily_review", args: [:]))

        #expect(generateCalled == true)
        #expect(outcome.status == "ok")
        #expect(outcome.resultJSON?.contains("\"available\":true") == true)
        #expect(outcome.resultJSON?.contains("\"critical_count\":1") == true)
        #expect(outcome.resultJSON?.contains("Missing primary key") == true)
    }

    @MainActor
    @Test func reportsWhyTheWorkloadWasNotAnalyzed() async {
        let summary = DailyReviewSummary(
            criticalCount: 0, warningCount: 1, infoCount: 0,
            topInsightTitles: ["Table has no primary key"], workloadSkipped: .production
        )
        let executor = GetDailyReviewToolExecutor(
            maybeGenerateDailyReview: { nil },
            latestDailyReview: { summary }
        )

        let outcome = await executor.execute(AIToolCall(id: "c1", name: "get_daily_review", args: [:]))

        #expect(outcome.resultJSON?.contains("\"workload_skipped\":\"production\"") == true)
    }

    /// The counts alone read as a complete review.
    @MainActor
    @Test func namesTheChecksThatDidNotRun() async throws {
        let summary = DailyReviewSummary(
            criticalCount: 0, warningCount: 0, infoCount: 0, topInsightTitles: [], checksNotRun: [.keyNearLimit],
            checksRunInPart: [.indexIdle], seesEverything: false, schemas: ["shop"]
        )
        let executor = GetDailyReviewToolExecutor(maybeGenerateDailyReview: { nil }, latestDailyReview: { summary })

        let outcome = await executor.execute(AIToolCall(id: "c1", name: "get_daily_review", args: [:]))

        let json = try #require(outcome.resultJSON)
        for part in [
            #""checks_not_run":["key_near_limit"]"#, #""checks_run_in_part":["index_idle"]"#, #""sees_every_table":false"#,
            #""only_schemas":["shop"]"#,
        ] {
            #expect(json.contains(part), "\(json)")
        }
    }

    @MainActor
    @Test func saysWhyThereIsNoDigest() async {
        let executor = GetDailyReviewToolExecutor(maybeGenerateDailyReview: { .plansNotPossible }, latestDailyReview: { nil })

        let outcome = await executor.execute(AIToolCall(id: "c1", name: "get_daily_review", args: [:]))

        #expect(outcome.resultJSON == #"{"available":false,"reason":"plans_not_possible_now"}"#)
    }

    @MainActor
    @Test func reportsUnavailableWhenNoDigestExistsAfterGenerating() async {
        let executor = GetDailyReviewToolExecutor(
            maybeGenerateDailyReview: { nil },
            latestDailyReview: { nil }
        )

        let outcome = await executor.execute(AIToolCall(id: "c1", name: "get_daily_review", args: [:]))

        #expect(outcome.status == "ok")
        #expect(outcome.resultJSON == #"{"available":false}"#)
    }

    @MainActor
    @Test func aDeniedLeaseNeverGeneratesOrReads() async {
        var generateCalled = false
        let executor = GetDailyReviewToolExecutor(
            maybeGenerateDailyReview: {
                generateCalled = true
                return nil
            },
            latestDailyReview: { nil }
        )
        let deniedLease = AIExecutionLease(validate: { false })

        let outcome = await executor.execute(
            AIToolCall(id: "c1", name: "get_daily_review", args: [:]), lease: deniedLease
        )

        #expect(outcome == .denied)
        #expect(generateCalled == false)
    }
}
