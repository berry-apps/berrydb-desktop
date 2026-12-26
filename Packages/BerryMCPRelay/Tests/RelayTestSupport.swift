import BerryMCP
import BerryMCPRelay
import BerryStore
import CryptoKit
import Darwin
import Foundation
import Synchronization

@testable import BerryCredentials

/// A folder under `/tmp` with a short name: a socket path must fit in
/// `sockaddr_un.sun_path`, and the per-user temporary directory alone takes
/// about half of it.
struct ShortFolder {
    let url: URL

    init() throws {
        let name = "bdr-" + UUID().uuidString.prefix(8)
        url = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent(String(name), isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    var socket: URL { url.appendingPathComponent("mcp.sock") }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}

/// A store with one enabled project rooted at `projectRoot`, sealed under an
/// integrity key held in memory, so verification never reads the Keychain.
struct RelayTestStore {
    let folder: URL
    let path: String
    let store: BerryStore
    let projectRoot: String
    let accessKeys: MCPAccessKeyStore
    let auditKeys = MCPAuditKeyStore(read: { nil }, write: { _ in false })

    init() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("berrydb-relay-\(UUID().uuidString)", isDirectory: true)
        let root = folder.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        projectRoot = MCPProjectSelector.canonicalPath(root.path)
        path = folder.appendingPathComponent("store.sqlite").path
        store = try BerryStore(path: path)
        let key = SymmetricKey(size: .bits256)
        let keyData = key.withUnsafeBytes { Data($0) }
        accessKeys = MCPAccessKeyStore(read: { keyData }, write: { _ in false })
        let project = MCPProject(
            id: UUID(), name: "Relay", isEnabled: true, workspaceRoots: [projectRoot], profiles: []
        )
        try store.saveMCPProject(project, sealingKey: key, previousKey: nil)
    }

    func remove() {
        try? FileManager.default.removeItem(at: folder)
    }
}

/// One client connection to a relay socket. Reads block a dispatch thread,
/// never a thread of the Swift concurrency pool the server's sessions run on.
final class RelayClient: @unchecked Sendable {
    let fd: Int32
    private var buffer = Data()
    private let lock = NSLock()

    init(path: String) throws {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno)!) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 120, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            close(fd)
            throw POSIXError(.init(rawValue: code)!)
        }
    }

    deinit {
        close(fd)
    }

    func write(_ text: String) throws {
        var data = Data(text.utf8)
        while !data.isEmpty {
            let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            guard written > 0 else { throw POSIXError(.init(rawValue: errno)!) }
            data = data.dropFirst(written)
        }
    }

    func send(_ message: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: message)
        try write(String(decoding: data, as: UTF8.self) + "\n")
    }

    func handshake(cwd: String, project: String? = nil) throws {
        var message: [String: Any] = ["relay": 1, "cwd": cwd, "helperVersion": "test"]
        message["project"] = project ?? NSNull()
        try send(message)
    }

    /// The next line without its newline, or nil at end of stream or after
    /// two minutes without one.
    func line() async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: self.blockingLine())
            }
        }
    }

    /// The next line parsed as a JSON object.
    func message() async -> [String: Any]? {
        guard let line = await line() else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
    }

    /// The response with `id`, skipping other messages.
    func response(id: Int) async -> [String: Any]? {
        while let message = await message() {
            if message["id"] as? Int == id, message["method"] == nil { return message }
        }
        return nil
    }

    private func blockingLine() -> String? {
        lock.lock()
        defer { lock.unlock() }
        while true {
            if let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = buffer[buffer.startIndex..<newline]
                buffer = Data(buffer[(newline + 1)...])
                return String(decoding: line, as: UTF8.self)
            }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            guard count > 0 else { return nil }
            buffer.append(contentsOf: chunk[..<count])
        }
    }

    static func initialize(id: Int, roots: Bool = false, experimental: [String: Any]? = nil) -> [String: Any] {
        var capabilities: [String: Any] = [:]
        if roots { capabilities["roots"] = ["listChanged": false] }
        if let experimental { capabilities["experimental"] = experimental }
        return [
            "jsonrpc": "2.0", "id": id, "method": "initialize",
            "params": [
                "protocolVersion": "2025-06-18",
                "capabilities": capabilities,
                "clientInfo": ["name": "relay-tests", "version": "1"],
            ],
        ]
    }

    static var initialized: [String: Any] { ["jsonrpc": "2.0", "method": "notifications/initialized"] }

    static func toolsList(id: Int) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "method": "tools/list", "params": [:]]
    }

    static func toolNames(_ response: [String: Any]?) -> [String] {
        let tools = (response?["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
        return tools.compactMap { $0["name"] as? String }
    }
}

/// Binds a socket at `url` and closes it without removing the file, as a
/// process that crashed while listening leaves it.
func leaveStaleSocket(at url: URL) throws {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    defer { close(fd) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(url.path.utf8)
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
        raw.copyBytes(from: bytes)
        raw[bytes.count] = 0
    }
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard result == 0 else { throw POSIXError(.init(rawValue: errno)!) }
}

/// Binds and listens at `url` the way a server that takes no lock would.
func listenWithoutLock(at url: URL) throws -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(url.path.utf8)
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
        raw.copyBytes(from: bytes)
        raw[bytes.count] = 0
    }
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard result == 0, listen(fd, 4) == 0 else {
        close(fd)
        throw POSIXError(.init(rawValue: errno)!)
    }
    return fd
}

/// Stops `relay` without holding up the test's own exit; a `defer` cannot await.
func stopSoon(_ relay: MCPRelayServer) {
    Task { await relay.stop() }
}

/// Whether `condition` holds within 150 seconds.
func eventually(_ condition: @escaping @Sendable () -> Bool) async -> Bool {
    for _ in 0..<15_000 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

/// A fact set once from any thread.
final class Flag: Sendable {
    private let value = Mutex(false)

    var isSet: Bool { value.withLock { $0 } }

    func set() { value.withLock { $0 = true } }

    func clear() { value.withLock { $0 = false } }
}
