import BerryDriverKit
import BerryGraph
import BerryMCP
import BerryStore
import Foundation
import MCP

/// The tools the server offers. Raw values use `[a-z0-9_]` only: a host hands
/// the name to its model API, and the Claude API requires
/// `^[a-zA-Z0-9_-]{1,128}$`, rejecting `.`
/// (https://platform.claude.com/docs/en/agents-and-tools/tool-use/define-tools).
public enum MCPToolName: String, CaseIterable, Sendable {
    case status = "berrydb_status"
    case listConnections = "berrydb_list_connections"
    case getSchema = "berrydb_get_schema"
    case searchSchema = "berrydb_search_schema"
    case graphQuery = "berrydb_graph_query"
    case getGraphStats = "berrydb_get_graph_stats"
    case getSchemaChanges = "berrydb_get_schema_changes"
    case getERDiagram = "berrydb_get_er_diagram"
    case executeReadQuery = "berrydb_execute_read_query"
    case dynamodbQuery = "berrydb_dynamodb_query"
}

/// Tool definitions, independent of any transport.
///
/// Invariant: every tool declares a closed input schema (`additionalProperties`
/// false) and an output schema, and only `berrydb_status` is listed when no
/// project is selected, so an unconfigured session exposes no metadata tool.
/// `berrydb_execute_read_query` and `berrydb_dynamodb_query` are each listed
/// only while the selected project has a connection that tool can run on.
public enum MCPToolCatalog {
    /// Largest serialized structured result a tool returns, in bytes.
    public static let maximumResultBytes = 1_048_576

    /// Tools listed for a context whose project has no live-read connection.
    public static func tools(for context: MCPProjectContext) -> [Tool] {
        tools(for: context, liveReadConnectionIDs: [])
    }

    /// Tools listed for a context whose project has no DynamoDB connection
    /// with live reads.
    public static func tools(for context: MCPProjectContext, liveReadConnectionIDs: Set<UUID>) -> [Tool] {
        tools(for: context, liveReadConnectionIDs: liveReadConnectionIDs, partitionQueryConnectionIDs: [])
    }

    /// Tools listed for a context: only `berrydb_status` unless a project is
    /// selected, the SQL live read tool only when `liveReadConnectionIDs`
    /// (`MCPMetadataService.liveReadConnectionIDs(in:)`) is not empty, and
    /// the DynamoDB query tool only when `partitionQueryConnectionIDs`
    /// (`MCPMetadataService.partitionQueryConnectionIDs(in:)`) is not empty.
    public static func tools(
        for context: MCPProjectContext, liveReadConnectionIDs: Set<UUID>, partitionQueryConnectionIDs: Set<UUID>
    ) -> [Tool] {
        guard case .selected = context else { return [definition(.status)] }
        return MCPToolName.allCases
            .filter { tool in
                switch tool {
                case .executeReadQuery: !liveReadConnectionIDs.isEmpty
                case .dynamodbQuery: !partitionQueryConnectionIDs.isEmpty
                default: true
                }
            }
            .map(definition)
    }

    private static func definition(_ tool: MCPToolName) -> Tool {
        let input: Value
        let output: Value
        let description: String
        switch tool {
        case .status:
            description = "Reports which BerryDB project this session serves and why none is selected. Call it first."
            input = object([:])
            output = statusOutput
        case .listConnections:
            description = "Lists the connections of the selected project that expose schema and graph metadata."
            input = object([:])
            output = object(["connections": array(of: connectionItem)], required: ["connections"])
        case .getSchema:
            description = "Lists tables and views of one connection from its last harvested schema, one page per call: at most 200, and fewer at full detail once a page reaches about 512 KB. Overview returns names; full adds columns, indexes and foreign keys, one entry per column; entries with the same key number form one foreign key. Full also adds rules: constraints, how each index is built, what each foreign key does on delete and update, collations, generated and identity columns and the query of a view, in the server's own words. exact_type is the type of a column with its length, precision or schema where type leaves that out, as on SQL Server. unknown lists what the server did not give, and rules_pending marks rules that were not read yet. (kept back) stands for a default, comment, check, expression, condition or query that exists and that the user has not allowed agents to read in the AI Agents settings of BerryDB, or that may hold a password, such as the default of a column named after one. Pass next_offset as offset for the next page; detail_pending marks an object whose columns were not read yet."
            input = object(
                [
                    "connection_id": connectionID,
                    "object_names": ["type": "array", "items": ["type": "string"], "maxItems": 50],
                    "detail": ["type": "string", "enum": ["overview", "full"], "default": "overview"],
                    "offset": ["type": "integer", "minimum": 0, "default": 0],
                ],
                required: ["connection_id"]
            )
            output = schemaOutput
        case .searchSchema:
            description = "Case-insensitive substring search over table, view, column and index names of one connection."
            input = object(
                [
                    "connection_id": connectionID,
                    "query": ["type": "string", "minLength": 1, "maxLength": 200],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 200, "default": 50],
                ],
                required: ["connection_id", "query"]
            )
            output = object(
                ["matches": array(of: matchItem), "checked_at": checkedAt, "stale": boolean],
                required: ["matches", "checked_at", "stale"]
            )
        case .graphQuery:
            description = "Runs a dependency-graph query on one connection: neighbors, path, blast_radius, circular_dependencies or top_centrality. neighbors and blast_radius need node; path needs from and to. A foreign key counts once, whatever number of columns it has, and views count with the tables they read; views_not_known counts views whose sources could not be read, so a list may lack them."
            input = object(
                [
                    "connection_id": connectionID,
                    "operation": operationSchema,
                    "node": ["type": "string"],
                    "from": ["type": "string"],
                    "to": ["type": "string"],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 50, "default": 10],
                ],
                required: ["connection_id", "operation"]
            )
            output = object(
                [
                    "operation": operationSchema, "result": ["type": ["object", "array"]],
                    "checked_at": checkedAt, "stale": boolean,
                ],
                required: ["operation", "result", "checked_at", "stale"]
            )
        case .getGraphStats:
            description = "Harvested statistics (rows, size, scans) for every table, or for one table and its indexes when object is given. A table with size_read_at has the rows and size_bytes of that earlier time, since the last reading did not get them: name that date with them. indexes_without_scans says since when this one server has counted no scan of an index, for the 100 watched longest; those marked unused were watched for 35 days, and unused_indexes has their names. Neither proves that an index can go: index_note says what to confirm first. Primary keys, unique indexes and indexes of foreign keys are left out, since they are needed without scans."
            input = object(["connection_id": connectionID, "object": ["type": "string"]], required: ["connection_id"])
            output = statsOutput
        case .getSchemaChanges:
            description = "Lists the schema changes BerryDB recorded for one connection, oldest first: tables and views added, changed (with a column and index diff) or removed, foreign keys added or removed, and rules_changed for constraints, foreign key actions, index conditions and view queries. Its facts have the value before and after. Unless the user allowed agents to read the texts of the schema, the definition of a check, exclusion constraint or view, expression, filter and the columns of an index on an expression are only named, and (kept back) stands for a default, as it always does for that of a column named after a secret; unreadable marks one the server did not give this time. Pass next_since as since for the next page; since also takes an ISO 8601 time."
            input = object(
                [
                    "connection_id": connectionID,
                    "since": ["type": "string", "maxLength": 64],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 200, "default": 50],
                ],
                required: ["connection_id"]
            )
            output = changesOutput
        case .getERDiagram:
            description = "Draws tables of one connection and the foreign keys between them as text: mermaid or dbml for a document, or text, in plain words, to read. Choose one schema, a list of tables, or one table with its neighbors up to distance foreign keys away; with none of these it draws every table. detail lists no columns (names), those in a primary or foreign key (keys), or all. A scope too large for one answer is refused with the number of tables in it, never cut. notes say what the diagram leaves out."
            input = object(
                [
                    "connection_id": connectionID,
                    "format": ["type": "string", "enum": ["mermaid", "dbml", "text"], "default": "mermaid"],
                    "detail": ["type": "string", "enum": ["names", "keys", "all"], "default": "keys"],
                    "schema": ["type": "string"],
                    "tables": ["type": "array", "items": ["type": "string"], "minItems": 1, "maxItems": 50],
                    "table": ["type": "string"],
                    "distance": ["type": "integer", "minimum": 1, "maximum": 5, "default": 1],
                ],
                required: ["connection_id"]
            )
            output = object(
                [
                    "format": text, "detail": text, "diagram": text, "table_count": integer, "relationship_count": integer,
                    "notes": array(of: text), "checked_at": checkedAt, "stale": boolean,
                ],
                required: ["format", "detail", "diagram", "table_count", "relationship_count", "notes", "checked_at", "stale"]
            )
        case .executeReadQuery:
            description = "Runs one read-only SQL statement on a connection whose live reads the user turned on, and returns at most row_limit rows. Placeholders are $1, $2, … on PostgreSQL and ? on MySQL, MariaDB and SQLite; pass their values in parameters. The database refuses any write. Results go to this host and its model provider."
            input = object(
                [
                    "connection_id": connectionID,
                    "sql": ["type": "string", "minLength": 1, "maxLength": 65_536],
                    "parameters": [
                        "type": "array", "maxItems": 100, "items": ["type": ["string", "number", "boolean", "null"]],
                    ],
                    "row_limit": ["type": "integer", "minimum": 1, "maximum": 100],
                ],
                required: ["connection_id", "sql"]
            )
            output = liveReadOutput
        case .dynamodbQuery:
            description = "Runs one DynamoDB Query on a connection whose live reads the user turned on: the items of one partition key value, optionally narrowed by a sort key condition, on the table or one of its indexes, one page per call. Items are DynamoDB attribute-value JSON. Pass next_cursor back as cursor for the next page. No Scan, no filter expression, no write. Results go to this host and its model provider."
            let name: Value = ["type": "string", "minLength": 3, "maxLength": 255]
            input = object(
                [
                    "connection_id": connectionID,
                    "table": name,
                    "index_name": name,
                    "partition_key": keyValue,
                    "sort_key": object(
                        [
                            "op": ["type": "string", "enum": ["eq", "lt", "le", "gt", "ge", "between", "begins_with"]],
                            "value": keyValue, "value2": keyValue,
                        ],
                        required: ["op", "value"]
                    ),
                    "projection": ["type": "array", "items": ["type": "string"], "maxItems": 50],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 100],
                    "cursor": ["type": "string", "maxLength": .int(MCPToolArguments.maximumCursorLength)],
                ],
                required: ["connection_id", "table", "partition_key"]
            )
            output = partitionQueryOutput
        }
        // A live read leaves BerryDB's store for the user's database, an
        // open world in the terms of `Tool.Annotations` (swift-sdk 0.12.1),
        // and the same statement answers differently as that data changes.
        let live = tool == .executeReadQuery || tool == .dynamodbQuery
        // The two others answer with what the user named in BerryDB.
        let hasDatabaseText = tool != .status && tool != .listConnections
        return Tool(
            name: tool.rawValue,
            description: hasDatabaseText ? description + " " + MCPDatabaseText.notice : description,
            inputSchema: input,
            annotations: .init(readOnlyHint: true, destructiveHint: false, idempotentHint: !live, openWorldHint: live),
            outputSchema: hasDatabaseText ? noted(output) : output
        )
    }

    /// The schema of an answer that carries `MCPDatabaseText.notice`.
    private static func noted(_ output: Value) -> Value {
        guard case var .object(schema) = output, case var .object(properties)? = schema["properties"] else { return output }
        properties["content_notice"] = text
        schema["properties"] = .object(properties)
        schema["required"] = .array((schema["required"]?.arrayValue ?? []) + ["content_notice"])
        return .object(schema)
    }

    // MARK: Schemas

    private static let connectionID: Value = ["type": "string", "format": "uuid"]
    private static let text: Value = ["type": "string"]
    private static let boolean: Value = ["type": "boolean"]
    private static let integer: Value = ["type": "integer"]
    /// When a pass last confirmed the stored schema; null when none has.
    private static let checkedAt: Value = ["type": ["string", "null"], "format": "date-time"]
    private static let operationSchema: Value = [
        "type": "string",
        "enum": ["neighbors", "path", "blast_radius", "circular_dependencies", "top_centrality"],
    ]

    private static func object(_ properties: [String: Value], required: [String] = []) -> Value {
        var schema: [String: Value] = [
            "type": "object", "properties": .object(properties), "additionalProperties": false,
        ]
        if !required.isEmpty { schema["required"] = .array(required.map { .string($0) }) }
        return .object(schema)
    }

    private static func array(of item: Value) -> Value {
        ["type": "array", "items": item]
    }

    private static let connectionItem: Value = object(
        [
            "id": connectionID, "name": text, "driver": text,
            "environment": ["type": "string", "enum": ["production", "unlabeled"]],
            "capabilities": array(of: text),
            "graph_harvested_at": ["type": ["string", "null"], "format": "date-time"],
            "checked_at": checkedAt, "stale": boolean, "stale_reason": staleReason,
            "detail_coverage": object(["detailed": integer, "total": integer], required: ["detailed", "total"]),
            "scope": ["type": ["array", "null"], "items": text],
            "hint": ["type": ["string", "null"]],
            "live_read_until": ["type": ["string", "null"], "format": "date-time"],
        ],
        required: [
            "id", "name", "driver", "environment", "capabilities", "graph_harvested_at",
            "checked_at", "stale", "stale_reason", "detail_coverage", "scope", "hint", "live_read_until",
        ]
    )

    private static let staleReason: Value = [
        "type": ["string", "null"],
        "enum": ["connection_failed", "permission_denied", "timeout", "cancelled", "store_write_failed", "introspection_failed", .null],
    ]

    private static let connectionFreshness: Value = object(
        [
            "id": connectionID, "name": text, "checked_at": checkedAt, "stale": boolean, "stale_reason": staleReason,
            "hint": ["type": ["string", "null"]],
        ],
        required: ["id", "name", "checked_at", "stale", "stale_reason", "hint"]
    )

    private static let matchItem: Value = object(
        ["name": text, "kind": text, "database": text, "table": text], required: ["name", "kind"]
    )

    private static let statusOutput: Value = object(
        [
            "state": ["type": "string", "enum": ["selected", "unconfigured"]],
            "reason": ["type": ["string", "null"]],
            "project": ["type": ["object", "null"], "properties": ["id": connectionID, "name": text]],
            "selected_by": ["type": ["string", "null"]],
            "workspace": ["type": ["string", "null"]],
            "live_reads": ["type": "string", "enum": ["available", "not_available"]],
            "integrity": ["type": ["string", "null"], "enum": ["verified", "unavailable", .null]],
            "connections": ["type": ["array", "null"], "items": connectionFreshness],
            "hint": ["type": ["string", "null"]],
        ],
        required: [
            "state", "reason", "project", "selected_by", "workspace", "live_reads", "integrity", "connections", "hint",
        ]
    )

    /// Rows are arrays aligned with `columns`: as object keys, column names
    /// would be renamed by the snake_case key encoding and a repeated name
    /// would keep one value only.
    private static let liveReadOutput: Value = object(
        [
            "columns": array(of: text),
            "rows": array(of: array(of: ["type": ["string", "null"]])),
            "row_count": integer, "truncated": boolean, "has_more_rows": boolean, "truncated_cells": integer,
            "byte_limit_reached": boolean, "elapsed_ms": integer, "redacted_columns": array(of: text),
        ],
        required: [
            "columns", "rows", "row_count", "truncated", "has_more_rows", "truncated_cells", "byte_limit_reached",
            "elapsed_ms", "redacted_columns",
        ]
    )

    /// A key value: text, or a whole number; the table's key schema decides
    /// which DynamoDB type it becomes.
    private static let keyValue: Value = ["type": ["string", "integer"]]

    /// Items are objects keyed by attribute name exactly as stored, each
    /// value one DynamoDB attribute-value entry such as `{"S": "…"}`.
    /// `next_cursor` and `consumed_capacity_units` are absent when there is
    /// none.
    private static let partitionQueryOutput: Value = {
        let attribute = object(["name": text, "type": ["type": "string", "enum": ["S", "N", "B"]]], required: ["name", "type"])
        let index = object(
            ["name": text, "partition_key": attribute, "sort_key": attribute], required: ["name", "partition_key"]
        )
        return object(
            [
                "items": array(of: ["type": "object"]),
                "item_count": integer,
                "key_schema": object(
                    ["partition_key": attribute, "sort_key": attribute, "index": index], required: ["partition_key"]
                ),
                "next_cursor": text,
                "consumed_capacity_units": ["type": "number"],
                "redacted_attributes": array(of: text),
                "omitted_attributes": array(of: object(
                    ["item": integer, "name": text, "bytes": integer], required: ["item", "name", "bytes"]
                )),
                "skipped_items": array(of: object(["index": integer, "bytes": integer], required: ["index", "bytes"])),
                "truncated": boolean,
                "elapsed_ms": integer,
            ],
            required: [
                "items", "item_count", "key_schema", "redacted_attributes", "omitted_attributes", "skipped_items",
                "truncated", "elapsed_ms",
            ]
        )
    }()

    /// Keeps of an answer of `tool` what its output schema describes. The
    /// answers are made of what the store holds, which has facts for the app
    /// alone and gets new ones. An answer has to conform to its schema
    /// (https://modelcontextprotocol.io/specification/2025-11-25/server/tools#output-schema),
    /// and a client can refuse the whole of one with an unknown key.
    static func described(_ answer: Value, of tool: MCPToolName) -> Value {
        definition(tool).outputSchema.map { described(answer, by: $0) } ?? answer
    }

    /// Reads `properties`, `additionalProperties` and `items`, all that the
    /// schemas here use. What a closed object describes only in `anyOf`,
    /// `oneOf` or `$ref` would be taken out.
    static func described(_ value: Value, by schema: Value) -> Value {
        guard let schema = schema.objectValue else { return value }
        switch value {
        case .array(let items):
            guard let item = schema["items"] else { return value }
            return .array(items.map { described($0, by: item) })
        case .object(let members):
            let properties = schema["properties"]?.objectValue ?? [:]
            let others = schema["additionalProperties"] ?? .bool(true)
            var kept: [String: Value] = [:]
            for (key, member) in members where properties[key] != nil || others != .bool(false) {
                kept[key] = described(member, by: properties[key] ?? others)
            }
            return .object(kept)
        default:
            return value
        }
    }

    /// What `TableRules` gives to a reader outside the app, as its own keys
    /// spell it.
    private static let tableRules: Value = {
        let names = array(of: text)
        let column = object(
            [
                "name": text, "collation": text, "comment": text, "expression": text,
                "generation": ["type": "string", "enum": ["stored", "virtual"]],
                "identity": text, "on_update": text, "invisible": boolean, "exact_type": text, "unknown": names,
            ],
            required: ["name"]
        )
        let kinds = TableRules.Constraint.Kind.allCases.map { Value.string($0.rawValue) }
        let constraint = object(
            [
                "name": text, "kind": ["type": "string", "enum": .array(kinds)], "columns": names, "definition": text,
                "enforced": boolean, "validated": boolean, "unknown": names,
            ],
            required: ["kind"]
        )
        let part = object(["text": text, "expression": boolean, "options": text], required: ["text"])
        let index = object(
            [
                "name": text, "method": text, "unique": boolean, "parts": array(of: part), "included": names,
                "filter": text, "properties": names, "valid": boolean, "unknown": names,
            ],
            required: ["name", "unique", "parts"]
        )
        let foreignKey = object(
            [
                "name": text, "columns": names, "referenced_database": text, "referenced_table": text,
                "referenced_columns": names, "on_delete": text, "on_update": text, "enforced": boolean,
                "validated": boolean, "unknown": names,
            ],
            required: ["columns", "referenced_columns"]
        )
        return object(
            [
                "columns": array(of: column), "constraints": array(of: constraint), "indexes": array(of: index),
                "foreign_keys": array(of: foreignKey), "view_text": text, "options": names, "collation": text,
                "comment": text, "unknown": names,
            ],
            required: ["columns", "constraints", "indexes", "foreign_keys"]
        )
    }()

    private static let schemaOutput: Value = {
        let column = object(
            [
                "name": text, "type": text, "nullable": ["type": "boolean"], "primary_key": ["type": "boolean"],
                "default_value": text,
            ],
            required: ["name", "type", "nullable", "primary_key"]
        )
        let index = object(
            ["name": text, "columns": array(of: text), "unique": ["type": "boolean"]],
            required: ["name", "columns", "unique"]
        )
        let foreignKey = object(
            [
                "column": text, "referenced_database": text, "referenced_table": text, "referenced_column": text,
                "key": integer, "position": integer,
            ],
            required: ["column", "referenced_table", "referenced_column", "key", "position"]
        )
        let item = object(
            [
                "name": text, "database": text, "kind": ["type": "string", "enum": ["table", "view"]],
                "columns": array(of: column), "indexes": array(of: index), "foreign_keys": array(of: foreignKey),
                "detail_pending": boolean, "rules": tableRules, "rules_pending": boolean,
            ],
            required: ["name", "kind", "columns", "indexes", "foreign_keys", "detail_pending"]
        )
        return object(
            [
                "objects": array(of: item), "omitted_count": integer,
                "harvested_at": ["type": "string", "format": "date-time"],
                "total": integer, "next_offset": ["type": ["integer", "null"]],
                "checked_at": checkedAt, "stale": boolean,
            ],
            required: ["objects", "omitted_count", "total", "next_offset", "checked_at", "stale"]
        )
    }()

    private static let changesOutput: Value = {
        let column = object(
            [
                "name": text, "type": text, "nullable": boolean, "default_value": text, "primary_key": boolean,
            ],
            required: ["name", "type", "nullable", "primary_key"]
        )
        let index = object(
            ["name": text, "unique": boolean, "columns": array(of: text)], required: ["name", "unique", "columns"]
        )
        let columnChange = object(["name": text, "from": column, "to": column], required: ["name", "from", "to"])
        let indexChange = object(["name": text, "from": index, "to": index], required: ["name", "from", "to"])
        let diff = object(
            [
                "columns_added": array(of: text), "columns_removed": array(of: text),
                "columns_changed": array(of: columnChange), "columns_reordered": boolean,
                "indexes_added": array(of: text), "indexes_removed": array(of: text),
                "indexes_changed": array(of: indexChange),
            ],
            required: [
                "columns_added", "columns_removed", "columns_changed", "columns_reordered",
                "indexes_added", "indexes_removed", "indexes_changed",
            ]
        )
        let fact = object(["name": text, "before": text, "after": text, "unreadable": boolean], required: ["name"])
        let ruleChange = object(
            [
                "part": ["type": "string", "enum": .array(TableRuleChange.Part.allCases.map { .string($0.rawValue) })],
                "kind": ["type": "string", "enum": ["added", "changed", "removed"]],
                "name": text, "relation": text, "facts": array(of: fact),
            ],
            required: ["part", "kind", "facts"]
        )
        let change = object(
            [
                "at": ["type": "string", "format": "date-time"],
                "kind": ["type": "string", "enum": ["added", "changed", "removed", "relation_added", "relation_removed", "rules_changed"]],
                "database": text, "name": text, "object_kind": ["type": "string", "enum": ["table", "view"]],
                "diff": diff, "relation": text, "rules": array(of: ruleChange),
            ],
            required: ["at", "kind", "name", "object_kind"]
        )
        return object(
            [
                "changes": array(of: change), "next_since": ["type": ["string", "null"]],
                "checked_at": checkedAt, "stale": boolean,
            ],
            required: ["changes", "next_since", "checked_at", "stale"]
        )
    }()

    private static let statsOutput: Value = {
        let fields: Value = ["type": "object", "additionalProperties": ["type": "string"]]
        let node = object(["name": text, "fields": fields], required: ["name", "fields"])
        let idle = object(
            ["database": text, "table": text, "name": text, "scans": text, "unused": boolean], required: ["table", "name", "scans"]
        )
        return object(
            [
                "tables": array(of: node), "unused_indexes": array(of: text),
                "indexes_without_scans": array(of: idle), "index_note": text,
                "table": text, "fields": fields, "indexes": array(of: node),
                "checked_at": checkedAt, "stale": boolean,
            ],
            required: ["checked_at", "stale"]
        )
    }()
}

/// Runs tool calls against the metadata service.
///
/// Invariants: unknown tools and malformed arguments are protocol errors
/// (`MCPError.invalidParams`); everything else is a tool result. Only
/// `MCPMetadataError` texts, which are written for the agent, are ever shown;
/// any other failure becomes a fixed text, because a store error can carry a
/// file path. A live read is served by `MCPLiveReadTool` and a DynamoDB query
/// by `MCPDynamoDBQueryTool`; the router answers either only in a server
/// built without that tool.
public struct MCPToolRouter: Sendable {
    static let noProjectText = "No BerryDB project is selected for this workspace. Call berrydb_status for details."
    static let tooLargeText = "Result too large; narrow the request"
    static let storeFailureText = "BerryDB could not read its store for this request."
    static let noLiveReadsText = "Live reads are not available in this helper."
    /// The status hint for a session no project folder matches. The working
    /// directory is the last input to selection, and the sandboxed helper
    /// reports only the one its launcher exported, so the hint names the two
    /// inputs that do not depend on it.
    static let noMatchingProjectHint =
        "No BerryDB project matches this folder. Pass --project <name> to berrydb-mcp, or open the folder in a client that sends workspace roots."

    private let metadata: MCPMetadataService

    public init(metadata: MCPMetadataService) {
        self.metadata = metadata
    }

    /// Throws `MCPError.invalidParams` for unknown tools and malformed arguments;
    /// returns `isError: true` results for expected failures.
    public func call(_ name: String, arguments: [String: Value]?, context: MCPProjectContext) throws -> CallTool.Result {
        try reply(name, arguments: arguments, context: context).result
    }

    /// As `call`, with the detail the audit log records. `profileID` is the
    /// connection the arguments named, on failures too.
    public func reply(_ name: String, arguments: [String: Value]?, context: MCPProjectContext) throws -> MCPToolReply {
        guard let tool = MCPToolName(rawValue: name) else { throw MCPError.invalidParams("Unknown tool") }
        if tool == .status {
            _ = try MCPToolArguments(arguments, allowing: MCPToolArguments.allowedKeys(for: tool))
            let result = try? Self.respond(structured: status(context), as: tool)
            return MCPToolReply(result: result ?? Self.failure(Self.storeFailureText), audit: MCPAuditDetail())
        }
        guard case let .selected(project, _, _) = context else {
            return .failure(Self.noProjectText, code: "no_project")
        }
        let arguments = try MCPToolArguments(arguments, allowing: MCPToolArguments.allowedKeys(for: tool))
        let detail = MCPAuditDetail(profileID: try? arguments.connectionID())
        do {
            guard let answer = try payload(of: tool, arguments, in: project, context: context) else {
                return .failure(Self.noLiveReadsText, code: "live_reads_unavailable", audit: detail)
            }
            let result = try Self.respond(structured: answer, as: tool)
            var audit = detail
            if MCPToolReply.isTooLargeRefusal(result) { audit.error = "result_too_large" }
            return MCPToolReply(result: result, audit: audit)
        } catch let error as MCPError {
            throw error
        } catch let error as MCPMetadataError {
            return .failure(error.description, code: "metadata", audit: detail)
        } catch {
            return .failure(Self.storeFailureText, code: "store", audit: detail)
        }
    }

    /// The whole answer of `tool`, of which `respond` gives what the output
    /// schema describes. Nil for the live reads, which have tools of their own.
    func payload(
        of tool: MCPToolName, _ arguments: MCPToolArguments, in project: MCPVerifiedProject, context: MCPProjectContext
    ) throws -> Value? {
        switch tool {
        case .status:
            return status(context)
        case .listConnections:
            let connections = try metadata.listConnections(in: project)
            return try MCPStructuredEncoding.value(ConnectionList(connections: connections))
        case .getSchema:
            let listing = try metadata.schema(
                in: project, connectionID: try arguments.connectionID(),
                objectNames: try arguments.objectNames(), detail: try arguments.schemaDetail(),
                offset: try arguments.offset()
            )
            return try MCPStructuredEncoding.value(Noted(listing))
        case .searchSchema:
            let matches = try metadata.searchSchema(
                in: project, connectionID: try arguments.connectionID(),
                query: try arguments.query(), limit: try arguments.searchLimit()
            )
            return try MCPStructuredEncoding.value(
                Noted(MatchList(matches: matches.value, checkedAt: matches.checkedAt, stale: matches.stale))
            )
        case .graphQuery:
            let result = try metadata.graphQuery(
                in: project, connectionID: try arguments.connectionID(), operation: try arguments.graphOperation()
            )
            return try MCPStructuredEncoding.value(Noted(Fresh(result)))
        case .getGraphStats:
            let stats = try metadata.graphStats(
                in: project, connectionID: try arguments.connectionID(), object: try arguments.statisticsObject()
            )
            return try MCPStructuredEncoding.value(Noted(Fresh(stats)))
        case .getSchemaChanges:
            let changes = try metadata.schemaChanges(
                in: project, connectionID: try arguments.connectionID(),
                since: try arguments.since(), limit: try arguments.changesLimit()
            )
            return try MCPStructuredEncoding.value(Noted(changes))
        case .getERDiagram:
            let diagram = try metadata.diagram(
                in: project, connectionID: try arguments.connectionID(), scope: try arguments.diagramScope(),
                format: try arguments.diagramFormat(), detail: try arguments.diagramDetail()
            )
            return try MCPStructuredEncoding.value(Noted(Fresh(diagram)))
        case .executeReadQuery, .dynamodbQuery:
            return nil
        }
    }

    func status(_ context: MCPProjectContext) -> Value {
        var fields: [String: Value]
        switch context {
        case let .selected(verified, source, workspace):
            fields = [
                "state": "selected", "reason": .null,
                "project": ["id": .string(verified.project.id.uuidString), "name": .string(verified.project.name)],
                "selected_by": .string(source.rawValue), "workspace": workspace.map { .string($0) } ?? .null,
                "integrity": verified.projectTagValid ? "verified" : "unavailable",
                "connections": connectionFreshness(in: verified), "hint": .null,
            ]
        case let .unconfigured(reason, workspace):
            fields = [
                "state": "unconfigured", "reason": .string(reason.rawValue), "project": .null,
                "selected_by": .null, "workspace": workspace.map { .string($0) } ?? .null,
                "integrity": reason == .integrityUnavailable ? Value.string("unavailable") : Value.null,
                "connections": .null,
                "hint": reason == .noMatchingProject ? Value.string(Self.noMatchingProjectHint) : Value.null,
            ]
        }
        fields["live_reads"] = liveReadsAvailable(context) ? "available" : "not_available"
        return .object(fields)
    }

    /// Whether the selected project has a connection the SQL live read or
    /// the DynamoDB query tool runs on, so the status agrees with the tools
    /// listed; false when the store cannot be read, so the status still
    /// answers.
    private func liveReadsAvailable(_ context: MCPProjectContext) -> Bool {
        guard case let .selected(project, _, _) = context,
              let ids = try? metadata.liveConnectionIDs(in: project)
        else { return false }
        return !ids.sql.isEmpty || !ids.partition.isEmpty
    }

    /// How current each connection's stored schema is, and why a stale one is,
    /// or null when the store cannot be read: the status must answer then
    /// too, since it is what an agent calls to learn what is wrong.
    private func connectionFreshness(in project: MCPVerifiedProject) -> Value {
        guard let connections = try? metadata.listConnections(in: project),
              let value = try? MCPStructuredEncoding.value(connections.map(ConnectionFreshness.init))
        else { return .null }
        return value
    }

    private struct ConnectionFreshness: Encodable {
        let id: UUID
        let name: String
        let checkedAt: Date?
        let stale: Bool
        let staleReason: String?
        let hint: String?

        init(_ connection: MCPConnectionDescriptor) {
            id = connection.id
            name = connection.name
            checkedAt = connection.checkedAt
            stale = connection.stale
            staleReason = connection.staleReason
            hint = connection.hint
        }

        private enum CodingKeys: String, CodingKey {
            case id, name, checkedAt, stale, staleReason, hint
        }

        /// Writes every optional field as null when it is nil, as the
        /// connection listing does.
        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(name, forKey: .name)
            try container.encode(checkedAt, forKey: .checkedAt)
            try container.encode(stale, forKey: .stale)
            try container.encode(staleReason, forKey: .staleReason)
            try container.encode(hint, forKey: .hint)
        }
    }

    /// The payload as an answer of `tool`, with snake_case keys.
    static func respond<T: Encodable>(_ payload: T, as tool: MCPToolName) throws -> CallTool.Result {
        try respond(structured: try MCPStructuredEncoding.value(payload), as: tool)
    }

    /// Returns what the output schema of `tool` describes of `value` as
    /// `structuredContent` and its serialized JSON as the text content: the
    /// protocol asks a tool that returns structured content to also return the
    /// serialized JSON in a text block, because hosts that ignore
    /// `structuredContent` would otherwise get no data at all. The size ceiling
    /// applies to that one JSON.
    ///
    /// It is serialized with sorted keys and unescaped slashes and no key
    /// conversion, so keys the caller spelled, such as DynamoDB's `BOOL` and
    /// `SS` tags, reach the host as written. Every case in `value` encodes to
    /// the JSON it was built from: callers never put `.data` in it.
    static func respond(structured value: Value, as tool: MCPToolName) throws -> CallTool.Result {
        let answer = MCPToolCatalog.described(value, of: tool)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(answer)
        guard data.count <= MCPToolCatalog.maximumResultBytes else { return Self.failure(Self.tooLargeText) }
        return CallTool.Result(
            content: [.text(text: String(decoding: data, as: UTF8.self), annotations: nil, _meta: nil)],
            structuredContent: Optional.some(answer)
        )
    }

    /// An error result keeps a plain one-line text; collapsing whitespace
    /// stops a name inside a metadata error from splitting it.
    static func failure(_ message: String) -> CallTool.Result {
        let line = message.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return CallTool.Result(content: [.text(text: line, annotations: nil, _meta: nil)], isError: true)
    }

    /// An answer with text of a database: its own JSON object plus the
    /// notice, added as `Fresh` adds its keys.
    struct Noted<Answer: Encodable>: Encodable {
        let answer: Answer

        init(_ answer: Answer) { self.answer = answer }

        private enum CodingKeys: String, CodingKey { case contentNotice }

        func encode(to encoder: any Encoder) throws {
            try answer.encode(to: encoder)
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(MCPDatabaseText.notice, forKey: .contentNotice)
        }
    }

    private struct ConnectionList: Encodable {
        let connections: [MCPConnectionDescriptor]
    }

    private struct MatchList: Encodable {
        let matches: [MCPSchemaMatch]
        let checkedAt: Date?
        let stale: Bool

        private enum CodingKeys: String, CodingKey {
            case matches, checkedAt, stale
        }

        /// `checkedAt` is written as null when nil, as in every answer.
        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(matches, forKey: .matches)
            try container.encode(checkedAt, forKey: .checkedAt)
            try container.encode(stale, forKey: .stale)
        }
    }

    /// A graph, statistics or diagram answer as its own JSON object plus `checkedAt`
    /// (null when nil) and `stale`. The answer writes its keys first; the
    /// keyed container asked for afterwards adds to that same object, which
    /// an `Encoder` permits as long as every container at that level is
    /// keyed (https://developer.apple.com/documentation/swift/encoder/container(keyedby:)).
    /// All three answer types encode as keyed objects.
    private struct Fresh<Answer: Encodable & Sendable>: Encodable {
        let answer: MCPAnswer<Answer>

        init(_ answer: MCPAnswer<Answer>) {
            self.answer = answer
        }

        private enum CodingKeys: String, CodingKey {
            case checkedAt, stale
        }

        func encode(to encoder: any Encoder) throws {
            try answer.value.encode(to: encoder)
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(answer.checkedAt, forKey: .checkedAt)
            try container.encode(answer.stale, forKey: .stale)
        }
    }
}

/// Encodes tool payloads as compact JSON with snake_case keys, sorted keys and
/// ISO-8601 dates. Slashes are left unescaped: a host can hand the text block
/// to the model verbatim, and `\/` in every path is noise there.
enum MCPStructuredEncoding {
    static func data<T: Encodable>(_ payload: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try encoder.encode(payload)
    }

    static func value<T: Encodable>(_ payload: T) throws -> Value {
        try value(from: data(payload))
    }

    /// The `Value` of serialized JSON, mapping each JSON value to the
    /// matching case by hand and never producing `.data`. Decoding with
    /// `Value.init(from:)` instead would turn every string shaped like a data
    /// URL (`data:…,…`) into `.data`, which encodes back as
    /// `data:<mime>;base64,…`, so a column named `data:,x` would read
    /// differently in the structured result and the text block. That decoder
    /// also builds a new regular expression for each string it checks
    /// (`Value.init(from:)` and `Data.isDataURL` in swift-sdk 0.12.1).
    static func value(from data: Data) throws -> Value {
        try value(of: JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
    }

    private static func value(of object: Any) throws -> Value {
        switch object {
        case is NSNull:
            return .null
        case let string as String:
            return .string(string)
        case let number as NSNumber:
            // JSONSerialization returns JSON booleans and numbers alike as
            // NSNumber (https://developer.apple.com/documentation/foundation/jsonserialization);
            // booleans are the CFBoolean singletons, and a number written
            // with a fraction or exponent is stored as a float type. Observed
            // on macOS 26.6 and pinned by `everyJSONKindMapsToItsValueCase`.
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            if CFNumberIsFloatType(number) { return .double(number.doubleValue) }
            return .int(number.intValue)
        case let array as [Any]:
            return .array(try array.map(value(of:)))
        case let members as [String: Any]:
            return .object(try members.mapValues(value(of:)))
        default:
            throw EncodingError.invalidValue(
                object, .init(codingPath: [], debugDescription: "Not a JSON value")
            )
        }
    }
}
