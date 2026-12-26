import BerryStore
import Foundation

/// Client-executed `get_slow_queries`: the slowest
/// recent successful queries — reuses `WorkspaceViewModel.slowestQueries(limit:)`
/// (same `query_history` the History tab already shows), no new analysis.
/// Base "ai" tier like `search_conversation`/`search_schema`, not
/// Intelligence-gated — History itself isn't gated either.
@MainActor
public final class GetSlowQueriesToolExecutor: AIToolExecutor {
    private let slowestQueries: (Int) -> [QueryHistoryEntry]
    /// Whether an entry is a request to a store without SQL.
    private let isRequest: (String) -> Bool
    /// A statement without its values, nil when the model may read it as it is.
    private let withoutValues: (String) -> String?

    /// How many are read, so that enough are there once the requests are
    /// left out.
    static let readLimit = 500

    public init(
        slowestQueries: @escaping (Int) -> [QueryHistoryEntry], isRequest: @escaping (String) -> Bool = StoredRequest.isOne,
        withoutValues: @escaping (String) -> String? = { _ in nil }
    ) {
        self.slowestQueries = slowestQueries
        self.isRequest = isRequest
        self.withoutValues = withoutValues
    }

    public var toolSpecs: [AIToolSpec] {
        [AIToolSpec(
            name: "get_slow_queries",
            description: "Return the slowest recent successful queries from local history, ranked by duration. Read-only, local metadata only.",
            parametersJSON: #"{"type":"object","properties":{"limit":{"type":"integer","description":"How many to return, default 10."}}}"#
        )]
    }

    public func execute(_ call: AIToolCall) async -> ToolOutcome {
        executeGet(call)
    }

    public func execute(_ call: AIToolCall, lease: AIExecutionLease) async -> ToolOutcome {
        guard lease.isValid else { return .denied }
        return executeGet(call)
    }

    private func executeGet(_ call: AIToolCall) -> ToolOutcome {
        guard call.name == "get_slow_queries" else { return .failed("Unknown tool '\(call.name)'") }
        let limit = call.args["limit"].flatMap(Int.init).map { max(1, min($0, 50)) } ?? 10
        let ranked = slowestQueries(Self.readLimit)
        let statements = ranked.filter { !isRequest($0.sql) }
        let entries = statements.prefix(limit)
        let masked = entries.map { withoutValues($0.sql) }
        let queries = zip(entries, masked).map { entry, masked -> [String: Any] in
            ["sql": masked ?? entry.sql, "duration_ms": entry.durationMS, "row_count": entry.rowCount ?? 0]
        }
        var payload: [String: Any] = ["queries": queries]
        if masked.contains(where: { $0 != nil }) { payload["note"] = MaskedStatements.note }
        let leftOut = ranked.count - statements.count
        if leftOut > 0 { payload["left_out"] = StoredRequest.note(leftOut) }
        let json = (try? JSONSerialization.data(withJSONObject: payload))
            .flatMap { String(data: $0, encoding: .utf8) } ?? #"{"queries":[]}"#
        return .ok(json)
    }
}
