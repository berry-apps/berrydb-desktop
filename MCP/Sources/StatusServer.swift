import BerryMCPTransport
import Foundation
import MCP

/// The MCP session the helper serves itself when the app cannot serve one:
/// a single `berrydb_status` tool whose answer says why and what to do. A
/// host still connects and lists tools, so the agent can pass that answer
/// on, where an exiting helper would only show up as a failed server.
enum StatusServer {
    /// The `reason` of the tool's structured result.
    static func reason(_ unavailable: RelayUnavailable) -> String {
        switch unavailable {
        case .notRunning: "app_not_running"
        case .noEnabledProject: "no_enabled_project"
        case .refused: "session_refused"
        case .versionMismatch: "relay_version_mismatch"
        case .noAnswer: "app_did_not_answer"
        }
    }

    /// The text of the tool's answer, also printed on standard error.
    static func message(_ unavailable: RelayUnavailable) -> String {
        switch unavailable {
        case .notRunning:
            "BerryDB is not running. Open BerryDB, or turn on 'Start BerryDB in the background for AI tools' in Settings → AI Agents."
        case .noEnabledProject:
            "No BerryDB project is turned on for AI tools. Turn one on in BerryDB under Settings → AI Agents, then start a new session."
        case let .refused(reason):
            "BerryDB refused the session: \(reason)."
        case let .versionMismatch(detail):
            "This berrydb-mcp and the running BerryDB use different relay versions (\(detail)). "
                + "Quit BerryDB and open it again, so both come from the same installation."
        case .noAnswer:
            "BerryDB closed the connection without answering. "
                + "Use the berrydb-mcp inside the BerryDB app that is running, or quit BerryDB and open it again."
        }
    }

    /// Serves standard input and output until the host closes input or a
    /// signal stops the server, then exits.
    static func run(_ unavailable: RelayUnavailable, shutdown: HelperShutdown) async -> Never {
        let message = message(unavailable)
        let status = Tool(
            name: "berrydb_status",
            description: "Says why BerryDB's database tools are unavailable in this session and how to make them available.",
            inputSchema: ["type": "object", "properties": [:]],
            annotations: .init(readOnlyHint: true)
        )
        let server = Server(
            name: "berrydb-mcp", version: HelperBundle.serverVersion,
            capabilities: .init(tools: .init(listChanged: false))
        )
        await server.withMethodHandler(ListTools.self) { _ in
            ListTools.Result(tools: [status])
        }
        let structured: Value? = ["reason": .string(reason(unavailable)), "message": .string(message)]
        let content: [Tool.Content] = [.text(text: message, annotations: nil, _meta: nil)]
        await server.withMethodHandler(CallTool.self) { parameters in
            // A host can call a tool it listed in an earlier session, when
            // the app was serving; it gets the same explanation, as an error.
            guard parameters.name == status.name else {
                return CallTool.Result(content: content, isError: true)
            }
            return CallTool.Result(content: content, structuredContent: structured, isError: false)
        }
        do {
            try await server.start(transport: HostCompatibleStdioTransport())
        } catch {
            HelperBundle.diagnose("cannot start the stdio transport")
            exit(1)
        }
        shutdown.serving { Task { await server.stop() } }
        // The receive loop ends on end of input or after a stop. A host that
        // closed standard input or signalled the helper reads no further
        // responses.
        await server.waitUntilCompleted()
        exit(0)
    }
}
