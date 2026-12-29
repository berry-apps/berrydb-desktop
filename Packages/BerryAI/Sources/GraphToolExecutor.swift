import BerryCore
import BerryDriverKit
import BerryGraph
import Foundation

/// Answers the `graph_query` tool against the stored schema. **Metadata
/// only, runs entirely local** — never touches the DBMS: each operation reads
/// the profile's current tables, views and foreign keys through `GraphReader`
/// and runs the pure-Swift graph algorithms over them. Callers name
/// tables/views by their plain name; the executor resolves them to node ids
/// and answers with names so the model never sees internal keys.
///
/// Ops: `neighbors`, `path`, `blast_radius`, `scc`, `top_centrality`.
///
/// Every operation reads the stored schema and walks a graph built from it,
/// which for a large schema takes long enough to stall the UI, so the work
/// runs in a detached task and the main actor only waits for the answer.
@MainActor
public final class GraphToolExecutor: AIToolExecutor {
    nonisolated private static let topKDefault = 10
    /// Of several tables with one name; a single one is given whole.
    nonisolated private static let rulesBytes = 32_768

    private let service: BerryGraphQueryService
    private let profileID: UUID
    /// A text of the schema without its values, nil when the model may read it
    /// as it is.
    public var withoutValues: (String) -> String? = { _ in nil }

    public init(reader: GraphReader, profileID: UUID) {
        self.service = BerryGraphQueryService(reader: reader)
        self.profileID = profileID
    }

    /// Answers from `service`, so a test can supply graphs that the stored
    /// schema cannot produce, such as two snapshots that disagree.
    init(service: BerryGraphQueryService, profileID: UUID) {
        self.service = service
        self.profileID = profileID
    }

    public var toolSpecs: [AIToolSpec] {
        [
            AIToolSpec(name: "get_stats", description: "Recorded statistics of the tables: rows, size and scans, or those of one table and its indexes when table is given. A table with size_read_at has the rows and size_bytes of that earlier time, since the last reading did not get them: name that date with them. indexes_without_scans says since when this one server has counted no scan of an index, for the 100 watched longest; those marked unused were watched for 35 days, and unused_indexes has their names. Neither proves that an index can go: index_note says what to confirm first. Primary keys, unique indexes and indexes of foreign keys are left out, since they are needed without scans.", parametersJSON: #"{"type":"object","properties":{"table":{"type":"string"}}}"#),
            AIToolSpec(name: "graph_query", description: "Query the schema dependency graph. op: neighbors|path|blast_radius|circular_dependencies|top_centrality|rules. rules returns the constraints, index options, foreign key actions, generated and identity columns, collations, comments and view text of one table as they were last read; its exact_type is the type of a column with its length, precision or schema where the listed type leaves that out; its unknown lists what the server did not give.", parametersJSON: #"{"type":"object","properties":{"op":{"type":"string","enum":["neighbors","path","blast_radius","circular_dependencies","top_centrality","rules"]},"table":{"type":"string"},"from":{"type":"string"},"to":{"type":"string"}},"required":["op"]}"#),
        ]
    }

    public func execute(_ call: AIToolCall) async -> ToolOutcome {
        guard call.name == "graph_query", call.args["op"]?.lowercased() == "rules" else {
            return await Task.detached(priority: .userInitiated) { [self] in answer(call) }.value
        }
        let read = await Task.detached(priority: .userInitiated) { [self] in Result { try rules(call.args) } }.value
        do {
            let entries = try read.get()
            guard !entries.isEmpty else { return .failed("graph_query: no table or view '\(Self.table(call.args))'") }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return .ok(String(decoding: try encoder.encode(entries.map { given($0) }), as: UTF8.self))
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    nonisolated private func answer(_ call: AIToolCall) -> ToolOutcome {
        guard call.name == "graph_query" || call.name == "get_stats" else {
            return .failed("Unknown tool '\(call.name)'")
        }

        do {
            if call.name == "get_stats" { return try getStats(call.args) }

            switch (call.args["op"] ?? "").lowercased() {
            case "neighbors": return try neighbors(call.args)
            case "path": return try path(call.args)
            case "blast_radius": return try blastRadius(call.args)
            case "scc", "circular_dependencies": return try scc()
            case "top_centrality": return try topCentrality(call.args)
            case let op:
                // Preserve the legacy executor's error precedence: an empty
                // profile reports the missing harvest before an invalid op.
                // Valid operations load exactly one persisted snapshot inside
                // the query service rather than preflighting it here.
                try service.validateSnapshot(profileID: profileID)
                return .failed("graph_query: unknown op '\(op)' " +
                    "(neighbors|path|blast_radius|scc|top_centrality|rules)")
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    public func execute(_ call: AIToolCall, lease: AIExecutionLease) async -> ToolOutcome {
        guard lease.isValid else { return .denied }
        let outcome = await execute(call)
        guard lease.isValid else { return .denied }
        return outcome
    }

    // MARK: - Ops

    nonisolated private func neighbors(_ args: [String: String]) throws -> ToolOutcome {
        let result = try service.neighbors(
            profileID: profileID, node: Self.table(args), resolution: .legacyFirstStableID
        )
        return .ok(Self.json([
            "node": result.node,
            "depends_on": result.dependsOn,
            "depended_on_by": result.dependedOnBy,
            "depends_on_known": result.dependsOnKnown,
            "views_not_known": result.viewsNotKnown,
        ]))
    }

    nonisolated private func path(_ args: [String: String]) throws -> ToolOutcome {
        let result = try service.path(
            profileID: profileID, from: args["from"] ?? "", to: args["to"] ?? "",
            resolution: .legacyFirstStableID
        )
        return .ok(Self.json([
            "from": result.from,
            "to": result.to,
            "reachable": result.reachable,
            "path": result.path,
        ]))
    }

    nonisolated private func blastRadius(_ args: [String: String]) throws -> ToolOutcome {
        let result = try service.blastRadius(
            profileID: profileID, node: Self.table(args), resolution: .legacyFirstStableID
        )
        return .ok(Self.json([
            "node": result.node,
            "impacted": result.impacted,
            "count": result.count,
            "views_not_known": result.viewsNotKnown,
        ]))
    }

    nonisolated private func scc() throws -> ToolOutcome {
        let result = try service.circularDependencies(profileID: profileID)
        return .ok(Self.json([
            "circular_dependencies": result.components,
            "has_cycles": result.hasCycles,
        ]))
    }

    nonisolated private func topCentrality(_ args: [String: String]) throws -> ToolOutcome {
        let k = args["k"].flatMap(Int.init) ?? Self.topKDefault
        let top = try service.topCentrality(profileID: profileID, limit: k).map {
            ["node": $0.node, "in_degree": $0.inDegree] as [String: Any]
        }
        return .ok(Self.json(["top_by_dependents": top]))
    }

    private struct Entry: Encodable, Sendable {
        let table: String
        var rules: TableRules?
        let rulesPending: Bool
        var note: String?
        enum CodingKeys: String, CodingKey { case table, rules, note, rulesPending = "rules_pending" }
    }

    /// The stored rules, in the form they are stored in.
    nonisolated private func rules(_ args: [String: String]) throws -> [Entry] {
        let page = try service.schema(
            profileID: profileID, objectNames: [Self.table(args)], detail: .full, offset: 0, limit: 10, maxBytes: Self.rulesBytes,
            includesRules: true
        )
        return page.objects.map { object in
            let qualified = object.database.map { "\($0).\(object.name)" } ?? object.name
            return Entry(table: qualified, rules: object.rules, rulesPending: object.rulesPending ?? true)
        }
    }

    /// The entry as the model may see it: a check, an expression or the query
    /// of a view can hold values, and a comment can hold a password.
    private func given(_ entry: Entry) -> Entry {
        guard var rules = entry.rules?.namingWhatKeysLack.withoutSecretComments else { return entry }
        var shown = entry
        let hidesValues = withoutValues("") != nil
        guard hidesValues else {
            shown.rules = rules
            return shown
        }
        func masked(_ text: String?) -> String? { text.map { withoutValues($0) ?? $0 } }
        rules.viewText = masked(rules.viewText)
        // Nothing tells a value in plain words from the others.
        if rules.comment != nil { rules.comment = KeptTitle.text }
        for place in rules.columns.indices {
            if rules.columns[place].comment != nil { rules.columns[place].comment = KeptTitle.text }
            rules.columns[place].expression = masked(rules.columns[place].expression)
            rules.columns[place].identity = masked(rules.columns[place].identity)
            rules.columns[place].onUpdate = masked(rules.columns[place].onUpdate)
        }
        for place in rules.constraints.indices {
            rules.constraints[place].definition = masked(rules.constraints[place].definition)
        }
        for place in rules.indexes.indices {
            rules.indexes[place].filter = masked(rules.indexes[place].filter)
            if rules.indexes[place].properties != nil { rules.indexes[place].properties = [KeptTitle.text] }
            rules.indexes[place].parts = rules.indexes[place].parts.map { part in
                guard part.isExpression == true else { return part }
                return TableRules.Index.Part(masked(part.text) ?? "", isExpression: true, options: part.options)
            }
        }
        shown.rules = rules
        shown.note = MaskedStatements.note
        return shown
    }

    /// The tool declares `table`; `node` is what its other operations read
    /// first.
    nonisolated private static func table(_ args: [String: String]) -> String { args["node"] ?? args["table"] ?? "" }

    // MARK: - get_stats

    /// Reads the harvested statistics rows — table size / rows / scan counts
    /// and indexes without scans. Metadata only; no DBMS access.
    /// With `table`, returns that table's stats plus its indexes; without,
    /// returns a per-table summary and the indexes without scans.
    nonisolated private func getStats(_ args: [String: String]) throws -> ToolOutcome {
        if let name = args["table"], !name.trimmingCharacters(in: .whitespaces).isEmpty {
            let result = try service.statistics(
                profileID: profileID, table: name, resolution: .legacyFirstStableID
            )
            var payload = result.fields as [String: Any]
            payload["table"] = result.table
            payload["index_note"] = result.indexNote
            payload["indexes"] = result.indexes.map { index -> [String: Any] in
                (["name": index.name] as [String: Any]).merging(index.fields) { _, new in new }
            }
            return .ok(Self.json(payload))
        }

        let result = try service.statistics(profileID: profileID)
        let tables = result.tables.map { table -> [String: Any] in
            (["name": table.name] as [String: Any]).merging(table.fields) { _, new in new }
        }
        var payload: [String: Any] = ["tables": tables, "unused_indexes": result.unusedIndexes]
        payload["indexes_without_scans"] = result.indexesWithoutScans.map { index -> [String: Any] in
            var entry: [String: Any] = ["table": index.table, "name": index.name, "scans": index.scans]
            entry["database"] = index.database
            entry["unused"] = index.unused
            return entry
        }
        payload["index_note"] = result.indexNote
        return .ok(Self.json(payload))
    }

    nonisolated private static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let string = String(data: data, encoding: .utf8) else { return "{}" }
        return string
    }
}
