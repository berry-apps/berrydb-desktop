import Foundation

// Minimal MCP (Model Context Protocol) client pieces — allowlist manifest,
// JSON-RPC 2.0 codec, line framing, and the connection abstraction. Self-written,
// no SDK. The real Process/Pipe stdio transport
// is a follow-up gated on the App Sandbox feasibility check.

/// One curated MCP server from the packaged allowlist.
/// `command`/`args` are fixed — never user-editable; only BerryDB changes them via a release.
public struct MCPServerManifest: Equatable, Sendable, Decodable {
    public let id: String
    public let name: String
    public let description: String
    public let command: String
    public let args: [String]
    public let enabledByDefault: Bool

    public init(id: String, name: String, description: String, command: String, args: [String], enabledByDefault: Bool) {
        self.id = id
        self.name = name
        self.description = description
        self.command = command
        self.args = args
        self.enabledByDefault = enabledByDefault
    }

    private enum CodingKeys: String, CodingKey { case id, name, description, launch, enabledByDefault }
    private enum LaunchKeys: String, CodingKey { case command, args }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        description = try c.decode(String.self, forKey: .description)
        let launch = try c.nestedContainer(keyedBy: LaunchKeys.self, forKey: .launch)
        command = try launch.decode(String.self, forKey: .command)
        args = try launch.decodeIfPresent([String].self, forKey: .args) ?? []
        enabledByDefault = try c.decodeIfPresent(Bool.self, forKey: .enabledByDefault) ?? false
    }
}

/// Parses the packaged `mcp-allowlist.json`.
public func parseMCPAllowlist(_ data: Data) throws -> [MCPServerManifest] {
    try JSONDecoder().decode([MCPServerManifest].self, from: data)
}

/// `Bundle.module`'s generated accessor traps if it can't find this
/// package's resource bundle in a packaged, signed `.app` — see the same
/// note on `berryModuleBundle` in BerryUI/Sources/Localization.swift, and
/// for the real crash this caused. Checks the correct
/// packaged-app and dev-run locations first; `.module` itself is only a last
/// resort (in practice, `swift test`, where it's already safe).
private let berryAIModuleBundle: Bundle = {
    let name = "BerryDB_BerryAI.bundle"
    if let url = Bundle.main.resourceURL?.appendingPathComponent(name), let bundle = Bundle(url: url) {
        return bundle
    }
    if let bundle = Bundle(url: Bundle.main.bundleURL.appendingPathComponent(name)) {
        return bundle
    }
    return .module
}()

public enum MCPAllowlist {
 /// The curated server list bundled with BerryAI.
    /// Returns [] if the resource is missing/unreadable rather than trapping.
    public static func bundled() -> [MCPServerManifest] {
        guard let url = berryAIModuleBundle.url(forResource: "mcp-allowlist", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let servers = try? parseMCPAllowlist(data) else { return [] }
        return servers
    }

    /// The enabled servers with at least one tool in `rejected`, in allowlist
    /// order. Other refusals (`skill:` shortcuts, built-in tools outside the
    /// account's plan) are left out: the user did not switch those on, and
    /// the assistant still has `load_skill` or the plan's own tools.
    public static func serversWithRejectedTools(
        _ rejected: [AIRejectedCapability], in allowlist: [MCPServerManifest], enabled: Set<String>
    ) -> [MCPServerManifest] {
        let refusedServers = Set(rejected.compactMap { MCPToolExecutor.parseToolName($0.id)?.server })
        return allowlist.filter { enabled.contains($0.id) && refusedServers.contains($0.id) }
    }
}

/// One tool a server exposes via `tools/list`.
public struct MCPToolSpec: Equatable, Sendable {
    public let name: String
    public let description: String
    public let inputSchemaJSON: String

    public init(name: String, description: String, inputSchemaJSON: String) {
        self.name = name
        self.description = description
        self.inputSchemaJSON = inputSchemaJSON
    }
}

/// A connected, initialized MCP server we can call tools on. The production impl
/// drives a subprocess over stdio; tests use a fake.
public protocol MCPServerConnection: Sendable {
    var serverID: String { get }
    /// `argumentsJSON` is the tool arguments as a JSON object string (Sendable).
    func callTool(name: String, argumentsJSON: String) async throws -> String
}

/// Minimal JSON-RPC 2.0 codec. One message per line.
public enum JSONRPC {
    /// A single-line JSON-RPC request.
    public static func encodeRequest(id: Int, method: String, params: [String: Any]) -> String {
        var object: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method]
        if !params.isEmpty { object["params"] = params }
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let string = String(data: data, encoding: .utf8) else { return "{}" }
        return string
    }

    public struct Response: Equatable {
        public let id: Int?
        /// `result` re-serialized as a JSON string (nil when the message is an error).
        public let result: String?
        public let error: String?
    }

    public static func decodeResponse(_ line: String) -> Response? {
        guard let data = line.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let id = object["id"] as? Int
        var result: String?
        if let value = object["result"],
           let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) {
            result = String(data: data, encoding: .utf8)
        }
        var error: String?
        if let e = object["error"] as? [String: Any] {
            error = e["message"] as? String ?? "JSON-RPC error"
        }
        return Response(id: id, result: result, error: error)
    }
}

/// Incremental line framer for line-delimited JSON over stdio. Emits complete
/// lines, dropping empties. It frames bytes, not text: a pipe read can end
/// inside a multi-byte UTF-8 character, so a line is decoded only once its
/// newline has arrived.
public final class LineFramer {
    private var buffer = Data()
    private let limit: Int
    public init() { limit = StreamLimitError.event }
    init(limit: Int) { self.limit = limit }

    /// Throws once a line that has not ended is longer than the limit. What
    /// comes after that belongs to no line, so the caller reads no further.
    public func feed(_ chunk: Data) throws -> [String] {
        // Bytes kept from earlier feeds contain no newline, so only the new
        // bytes are searched; a long line arriving in many reads stays linear.
        var searchFrom = buffer.endIndex
        buffer.append(chunk)
        var lineStart = buffer.startIndex
        var lines: [String] = []
        while let newline = buffer[searchFrom...].firstIndex(of: 0x0A) {
            let line = buffer[lineStart..<newline]
            if !line.isEmpty, let text = String(data: line, encoding: .utf8) {
                lines.append(text)
            }
            lineStart = newline + 1
            searchFrom = lineStart
        }
        if lineStart > buffer.startIndex {
            buffer.removeSubrange(buffer.startIndex..<lineStart)
        }
        guard buffer.count <= limit else {
            buffer = Data()
            throw StreamLimitError(sender: "The MCP server", limit: limit)
        }
        return lines
    }
}
