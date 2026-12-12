import BerryCore
import Foundation
import os

/// Approval for one MCP tool call. MCP tools are
/// black boxes — no DangerGuard classification is possible — so unless the user
/// has trusted the server, every call prompts. Distinct from the SQL AIApprovalGate.
@MainActor
public protocol MCPApprovalGate {
    func approveMCP(serverID: String, toolName: String, argumentsJSON: String, forcePrompt: Bool) async -> Bool
}

/// Routes `mcp:<server>:<tool>` calls to the right connected MCP server and
/// advertises those servers' tools. Namespacing
/// keeps MCP tools from colliding with the built-in SQL/graph/skill tools.
///
/// Tools are fetched once (via `tools/list`) when a server is enabled and passed
/// in here, so `toolSpecs` stays synchronous — the async work is the one-time
/// discovery the caller does, plus `callTool` at execution time.
@MainActor
public final class MCPToolExecutor: AIToolExecutor {
    public struct ConnectedServer {
        public let connection: any MCPServerConnection
        public let tools: [MCPToolSpec]
        public init(connection: any MCPServerConnection, tools: [MCPToolSpec]) {
            self.connection = connection
            self.tools = tools
        }
    }

    private var servers: [String: ConnectedServer]
    private let gate: (any MCPApprovalGate)?
    private var generation: UInt64 = 0
    /// The error each enabled server failed to start with, by server id,
    /// until the next `disconnectAll`.
    public private(set) var connectionFailures: [String: String] = [:]

    private static let log = Logger(subsystem: "dev.berrydb", category: "mcp-client")

    public init(servers: [ConnectedServer] = [], gate: (any MCPApprovalGate)? = nil) {
        var map: [String: ConnectedServer] = [:]
        for server in servers { map[server.connection.serverID] = server }
        self.servers = map
        self.gate = gate
    }

    /// Spawns each enabled allowlisted server and caches its `tools/list`.
    /// A server that fails to launch or to complete the handshake is
    /// skipped, not fatal, and recorded in `connectionFailures` and the log:
    /// the app runs these commands inside its App Sandbox, so one that works
    /// from a terminal can still fail here.
    public func connect(_ manifests: [MCPServerManifest], enabled: Set<String>) async {
        for manifest in manifests where enabled.contains(manifest.id) && servers[manifest.id] == nil {
            let connection = ProcessMCPServerConnection(manifest: manifest)
            do {
                let tools = try await connection.start()
                servers[manifest.id] = ConnectedServer(connection: connection, tools: tools)
                connectionFailures[manifest.id] = nil
                generation &+= 1
            } catch {
                // Read before shutdown(), which terminates a process still
                // running. /usr/bin/env exits with 127 when the command is
                // not on PATH.
                let status = await connection.exitStatus().map(String.init) ?? "none"
                await connection.shutdown()
                let reason = String(describing: error)
                connectionFailures[manifest.id] = reason
                // The error text can come from the server and may repeat a
                // secret it was given, so only its case is public.
                let errorCase = Self.caseName(of: error)
                Self.log.error(
                    "MCP server \(manifest.id, privacy: .public) did not start: \(errorCase, privacy: .public), exit status \(status, privacy: .public): \(reason, privacy: .private)")
            }
        }
    }

    /// The error's case without its payload, safe to log publicly.
    nonisolated static func caseName(of error: any Error) -> String {
        guard let error = error as? ProcessMCPServerConnection.MCPError else {
            return String(describing: type(of: error))
        }
        switch error {
        case .launchFailed: return "launchFailed"
        case .serverError: return "serverError"
        case .timedOut: return "timedOut"
        case .notRunning: return "notRunning"
        }
    }

    /// Tears down every connected server (on rebind / disable).
    public func disconnectAll() async {
        let hadServers = !servers.isEmpty
        for server in servers.values {
            if let process = server.connection as? ProcessMCPServerConnection {
                await process.shutdown()
            }
        }
        servers.removeAll()
        connectionFailures.removeAll()
        if hadServers { generation &+= 1 }
    }

    public var capabilityGeneration: String {
        let identities = servers.values
            .flatMap { server in
                server.tools.map { "\(server.connection.serverID):\($0.name)" }
            }
            .sorted()
            .joined(separator: ",")
        return "mcp:\(generation):\(identities)"
    }

    public var toolSpecs: [AIToolSpec] {
        servers.values.flatMap { server in
            server.tools.map { tool in
                AIToolSpec(
                    name: "mcp:\(server.connection.serverID):\(tool.name)",
                    description: tool.description,
                    parametersJSON: tool.inputSchemaJSON
                )
            }
        }
    }

    public func execute(_ call: AIToolCall) async -> ToolOutcome {
        await execute(call, lease: .alwaysValid())
    }

    public func execute(_ call: AIToolCall, lease: AIExecutionLease) async -> ToolOutcome {
        guard lease.isValid else { return .denied }
        let expectedGeneration = capabilityGeneration
        guard let (serverID, toolName) = Self.parseToolName(call.name) else {
            return .failed("Not an MCP tool: '\(call.name)'")
        }
        guard let server = servers[serverID] else {
            return .failed("No enabled MCP server '\(serverID)'")
        }
        let argumentsJSON = Self.argumentsJSON(call.args)
 // MCP tools are black boxes — always ask unless the server is trusted.
        if call.approval == "always", gate == nil {
            return .denied
        }
        DiagnosticLog.default.event(
            "mcp awaiting approval", detail: "server=\(serverID) tool=\(toolName)"
        )
        if let gate, await gate.approveMCP(
            serverID: serverID,
            toolName: toolName,
            argumentsJSON: argumentsJSON,
            forcePrompt: call.approval == "always"
        ) == false {
            return .denied
        }
        DiagnosticLog.default.event(
            "mcp approval granted", detail: "server=\(serverID) tool=\(toolName)"
        )
        guard lease.isValid,
              capabilityGeneration == expectedGeneration,
              servers[serverID] != nil else {
            return .denied
        }
        do {
            guard lease.isValid else { return .denied }
            DiagnosticLog.default.event(
                "mcp callTool begin", detail: "server=\(serverID) tool=\(toolName)"
            )
            let result = try await server.connection.callTool(name: toolName, argumentsJSON: argumentsJSON)
            DiagnosticLog.default.event(
                "mcp callTool end", detail: "server=\(serverID) tool=\(toolName)"
            )
            guard lease.isValid,
                  capabilityGeneration == expectedGeneration else {
                return .denied
            }
            return .ok(#"{"result":\#(Self.jsonString(result))}"#)
        } catch {
            guard lease.isValid,
                  capabilityGeneration == expectedGeneration else {
                return .denied
            }
            return .failed(error.localizedDescription)
        }
    }

    /// Splits `mcp:<server>:<tool>`. Negotiated dynamic IDs use exactly these
    /// three safe segments; additional colons are rejected by the host.
    nonisolated static func parseToolName(_ name: String) -> (server: String, tool: String)? {
        guard name.hasPrefix("mcp:") else { return nil }
        let rest = name.dropFirst("mcp:".count)
        guard let colon = rest.firstIndex(of: ":") else { return nil }
        let server = String(rest[..<colon])
        let tool = String(rest[rest.index(after: colon)...])
        guard !server.isEmpty, !tool.isEmpty else { return nil }
        return (server, tool)
    }

    /// Flat string tool args → a JSON object string, parsing each value as JSON
    /// when it looks like it (numbers/objects/arrays), else keeping the string.
    private static func argumentsJSON(_ args: [String: String]) -> String {
        var out: [String: Any] = [:]
        for (key, value) in args {
            if let data = value.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
                out[key] = parsed
            } else {
                out[key] = value
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: out),
              let string = String(data: data, encoding: .utf8) else { return "{}" }
        return string
    }

    private static func jsonString(_ string: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [string], options: [])) ?? Data("[\"\"]".utf8)
        // Strip the wrapping [ ] to get a single JSON string literal.
        let wrapped = String(data: data, encoding: .utf8) ?? "[\"\"]"
        return String(wrapped.dropFirst().dropLast())
    }
}
