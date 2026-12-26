import BerryGraph
import Foundation

/// Client-executed `simulate_impact`:
/// quantifies the blast radius of changing a table against real recent query
/// workload — reuses `WorkspaceViewModel.simulateImpact(_:)` (already backs
/// Graph Explorer's "Quantified impact" panel) rather than duplicating it.
/// Harmless: read-only, never touches the database.
@MainActor
public final class SimulateImpactToolExecutor: AIToolExecutor {
    /// nil only when the feature itself is unavailable (no Intelligence
    /// entitlement, or nothing harvested yet) — an unrecognized table name
    /// still returns a (empty) report rather than nil, same contract as
    /// `WorkspaceViewModel.simulateImpact`.
    private let simulateImpact: (String) async -> ImpactSimulator.Report?
    /// A statement without its values, nil when the model may read it as it is.
    private let withoutValues: (String) -> String?

    public init(
        simulateImpact: @escaping (String) async -> ImpactSimulator.Report?,
        withoutValues: @escaping (String) -> String? = { _ in nil }
    ) {
        self.simulateImpact = simulateImpact
        self.withoutValues = withoutValues
    }

    public var toolSpecs: [AIToolSpec] {
        [AIToolSpec(
            name: "simulate_impact",
            description: "Estimate the impact of changing a table — quantifies blast radius (tables reachable via FK/derived dependencies) against real recent query workload (which queries touch it, how often). Never touches the database.",
            parametersJSON: #"{"type":"object","properties":{"table":{"type":"string"}},"required":["table"]}"#
        )]
    }

    public func execute(_ call: AIToolCall) async -> ToolOutcome {
        await executeSimulate(call)
    }

    public func execute(_ call: AIToolCall, lease: AIExecutionLease) async -> ToolOutcome {
        guard lease.isValid else { return .denied }
        return await executeSimulate(call)
    }

    private func executeSimulate(_ call: AIToolCall) async -> ToolOutcome {
        guard call.name == "simulate_impact" else { return .failed("Unknown tool '\(call.name)'") }
        guard let table = call.args["table"], !table.isEmpty else { return .failed("Missing 'table'") }
        guard let report = await simulateImpact(table) else {
            return .failed("Impact simulation isn't available right now (Intelligence entitlement or a harvested schema is required)")
        }
        let statements = report.affectedQueries.filter { !StoredRequest.isOne($0.sql) }
        let masked = statements.map { withoutValues($0.sql) }
        let queries = zip(statements, masked).map { query, masked -> [String: Any] in
            ["sql": masked ?? query.sql, "frequency": query.frequency]
        }
        var payload: [String: Any] = [
            "affected_tables": report.affectedTables,
            "affected_queries": queries,
            "total_call_count": statements.reduce(0) { $0 + $1.frequency },
        ]
        let leftOut = report.affectedQueries.count - statements.count
        if leftOut > 0 { payload["left_out"] = StoredRequest.note(leftOut) }
        if masked.contains(where: { $0 != nil }) { payload["note"] = MaskedStatements.note }
        let json = (try? JSONSerialization.data(withJSONObject: payload))
            .flatMap { String(data: $0, encoding: .utf8) }
            ?? #"{"affected_tables":[],"affected_queries":[],"total_call_count":0}"#
        return .ok(json)
    }
}
