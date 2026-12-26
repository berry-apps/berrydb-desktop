import BerryMCP
import Darwin
import Foundation

/// The first line a helper sends on a relay connection, before any MCP
/// message: `{"relay":1,"cwd":"<absolute path>","project":"<argument or
/// null>","helperVersion":"<version>"}`. The session it opens is selected
/// from `cwd` and `project` exactly as the helper selects one when it serves
/// standard input and output itself.
public struct RelayHandshake: Sendable, Equatable {
    /// The helper's working directory, always absolute.
    public let cwd: String
    /// The helper's `--project` argument, parsed as the helper parses it.
    public let project: MCPProjectReference?
    /// The short version string of the helper's app.
    public let helperVersion: String

    public init(cwd: String, project: MCPProjectReference?, helperVersion: String) {
        self.cwd = cwd
        self.project = project
        self.helperVersion = helperVersion
    }

    /// The only protocol version of the relay.
    static let version = 1

    /// Bytes of the handshake line, newline included. A working directory
    /// path is at most `PATH_MAX` (1024) bytes on macOS, so a real handshake
    /// is far shorter; the bound keeps a client that never sends a newline
    /// from growing the line without limit.
    static let maximumLineBytes = 64 * 1024

    static let acceptedLine = Data(#"{"relay":1,"ok":true}"#.utf8 + [UInt8(ascii: "\n")])

    static func refusedLine(_ error: RelayHandshakeError) -> Data {
        refusedLine(error.description)
    }

    static func refusedLine(_ text: String) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let quoted = (try? encoder.encode(text)).map { String(decoding: $0, as: UTF8.self) } ?? #""""#
        return Data(#"{"relay":1,"ok":false,"error":\#(quoted)}"#.utf8 + [UInt8(ascii: "\n")])
    }

    /// Parses one handshake line, without its newline. The version is read
    /// on its own first, so a helper speaking another version of the relay
    /// is told so even when the rest of its line has a different shape.
    static func parse(_ line: Data) throws -> RelayHandshake {
        struct Version: Decodable {
            let relay: Int
        }
        struct Wire: Decodable {
            let cwd: String
            let project: String?
            let helperVersion: String
        }
        // JSONDecoder refuses `true` for an Int, which JSONSerialization
        // would read as 1.
        guard let announced = try? JSONDecoder().decode(Version.self, from: line) else {
            throw RelayHandshakeError.malformed
        }
        guard announced.relay == version else { throw RelayHandshakeError.unsupportedVersion(announced.relay) }
        guard let wire = try? JSONDecoder().decode(Wire.self, from: line) else {
            throw RelayHandshakeError.malformed
        }
        guard wire.cwd.hasPrefix("/") else { throw RelayHandshakeError.relativeWorkingDirectory }
        // A path with NUL cannot reach a system call intact, and macOS
        // refuses paths of PATH_MAX bytes or more, terminator included
        // (`PATH_MAX` is 1024 in <sys/syslimits.h>).
        guard !wire.cwd.utf8.contains(0), wire.cwd.utf8.count < Int(PATH_MAX) else {
            throw RelayHandshakeError.invalidWorkingDirectory
        }
        var project: MCPProjectReference?
        if let argument = wire.project {
            guard let reference = MCPProjectReference(argument: argument) else {
                throw RelayHandshakeError.invalidProject
            }
            project = reference
        }
        return RelayHandshake(cwd: wire.cwd, project: project, helperVersion: wire.helperVersion)
    }

    /// Reads the handshake line from the blocking socket `descriptor`, one
    /// byte at a time. Reading stops at the newline, so every byte the helper
    /// sent after it, such as an `initialize` request written in the same
    /// call, stays in the socket for the MCP transport to read. A handshake
    /// is read once per connection and is a few hundred bytes long.
    static func read(from descriptor: Int32) throws -> RelayHandshake {
        var line = Data()
        var byte: UInt8 = 0
        while true {
            let count = Darwin.read(descriptor, &byte, 1)
            if count < 0, errno == EINTR { continue }
            guard count == 1 else { throw RelayHandshakeError.endOfStream }
            if byte == UInt8(ascii: "\n") { return try parse(line) }
            guard line.count + 1 < maximumLineBytes else { throw RelayHandshakeError.tooLong }
            line.append(byte)
        }
    }
}

/// Why a handshake was refused. `description` is the text of the refusal
/// line's `error` member.
enum RelayHandshakeError: Error, Equatable, CustomStringConvertible {
    case malformed
    case unsupportedVersion(Int)
    case relativeWorkingDirectory
    case invalidWorkingDirectory
    case invalidProject
    case tooLong
    /// The connection ended or timed out before a newline; nothing is sent.
    case endOfStream

    var description: String {
        switch self {
        case .malformed: "malformed handshake"
        case let .unsupportedVersion(announced): "unsupported relay version \(announced)"
        case .relativeWorkingDirectory: "cwd must be an absolute path"
        case .invalidWorkingDirectory: "cwd is not a valid path"
        case .invalidProject: "project must be a project UUID or name"
        case .tooLong: "handshake line too long"
        case .endOfStream: "no handshake"
        }
    }
}
