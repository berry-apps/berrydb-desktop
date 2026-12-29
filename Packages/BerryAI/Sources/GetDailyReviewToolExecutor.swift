import BerryGraph
import Foundation

/// Client-executed `get_daily_review`: reads today's Daily Review digest,
/// generating one first if none exists yet or today's is overdue, through
/// `WorkspaceViewModel.maybeGenerateDailyReview` and `latestDailyReview`.
/// Read-only, local metadata only.
@MainActor
public final class GetDailyReviewToolExecutor: AIToolExecutor {
    private let maybeGenerateDailyReview: () async -> DailyReviewAbsence?
    private let latestDailyReview: () -> DailyReviewSummary?

    public init(
        maybeGenerateDailyReview: @escaping () async -> DailyReviewAbsence?,
        latestDailyReview: @escaping () -> DailyReviewSummary?
    ) {
        self.maybeGenerateDailyReview = maybeGenerateDailyReview
        self.latestDailyReview = latestDailyReview
    }

    public var toolSpecs: [AIToolSpec] {
        [AIToolSpec(
            name: "get_daily_review",
            description: "Read today's Daily Review digest — counts of the open findings about the schema and the recent queries, and the top titles: critical is what can stop work, warning is what the database cannot answer by itself and each recent query whose plan reads a whole table, info is what could be tidied. A count of 0 means that the checks which ran found nothing, not that nothing is wrong: checks_not_run names those that did not run, checks_run_in_part those that left out some tables, and both have to be told with the counts. sees_every_table is false when this account may not see every table and view, and only_schemas is there when no other schema was read. Refreshed at most once a day. Generates one now if none exists yet or today's is overdue. Without one, reason says why: production, not_for_this_connection when the connection is not saved, shows another database than its own or cannot be checked, schema_not_read, schema_being_read, no_tables, or plans_not_possible_now while a transaction or session setting is open or no separate connection can be had. Read-only, local metadata only.",
            parametersJSON: #"{"type":"object","properties":{}}"#
        )]
    }

    public func execute(_ call: AIToolCall) async -> ToolOutcome {
        await executeGet(call)
    }

    public func execute(_ call: AIToolCall, lease: AIExecutionLease) async -> ToolOutcome {
        guard lease.isValid else { return .denied }
        let outcome = await executeGet(call)
        guard lease.isValid else { return .denied }
        return outcome
    }

    private func executeGet(_ call: AIToolCall) async -> ToolOutcome {
        guard call.name == "get_daily_review" else { return .failed("Unknown tool '\(call.name)'") }
        let absence = await maybeGenerateDailyReview()
        guard let summary = latestDailyReview() else {
            return .ok(absence.map { #"{"available":false,"reason":"\#($0.rawValue)"}"# } ?? #"{"available":false}"#)
        }
        var payload: [String: Any] = [
            "available": true,
            "critical_count": summary.criticalCount,
            "warning_count": summary.warningCount,
            "info_count": summary.infoCount,
            "top_insight_titles": summary.topInsightTitles,
        ]
        // Without these the counts read as a complete review.
        if let reason = summary.workloadSkipped { payload["workload_skipped"] = reason.rawValue }
        payload["checks_not_run"] = summary.checksNotRun?.map(\.rawValue)
        payload["checks_run_in_part"] = summary.checksRunInPart?.map(\.rawValue)
        payload["sees_every_table"] = summary.seesEverything
        payload["only_schemas"] = summary.schemas
        let json = (try? JSONSerialization.data(withJSONObject: payload))
            .flatMap { String(data: $0, encoding: .utf8) } ?? #"{"available":false}"#
        return .ok(json)
    }
}
