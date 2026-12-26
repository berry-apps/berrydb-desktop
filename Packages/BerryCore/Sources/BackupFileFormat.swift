import BerryDriverKit
import Foundation

/// The first line of a `.sql` backup of this app, which says how the file is
/// to be read.
///
///     -- BerryDB backup; format=2; engine=mysql; server=8.4.13; consistency=snapshot; checksum=sha256
///
/// Format 2 marks where each statement ends the way the engine's own client
/// reads it: `DELIMITER` for MySQL and MariaDB, `GO` for SQL Server, and
/// `END;` for a SQLite trigger. Its last line is `endLine`. With `checksum`,
/// `BackupContents` describes the lines before that one.
///
/// Format 1, written up to version 1.2.2, starts with `-- BerryDB backup — `
/// and the name of the connection. It puts each routine under a heading and
/// says nothing about the `;` in its body, see `Format1BackupModules`.
public enum BackupFileHeader: Equatable, Sendable {
    case format1
    case format2(Format2)
    /// Written by a later version of this app, or changed since.
    case unknownFormat

    public struct Format2: Equatable, Sendable {
        public var engine: DriverID
        /// As the server names it, or `unknown`.
        public var server: String
        public var consistency: Consistency

        public init(engine: DriverID, server: String, consistency: Consistency) {
            self.engine = engine
            self.server = server
            self.consistency = consistency
        }
    }

    public enum Consistency: String, Sendable {
        /// Each table was read on its own, so a change made meanwhile can be
        /// in one table and missing in another.
        case none
        /// All tables are from the moment the backup started.
        case snapshot
    }

    /// The last line of a complete file. One that a full disk or a stopped
    /// backup cut short does not have it.
    static let endLine = "-- BerryDB backup complete"
    private static let start = "-- BerryDB backup"
    private static let headLength = 4096

    /// Nil for a file that is not a backup of this app.
    init?(firstLine: some StringProtocol) {
        guard firstLine.hasPrefix(Self.start) else { return nil }
        let rest = firstLine.dropFirst(Self.start.count)
        if rest.hasPrefix(" — ") {
            self = .format1
            return
        }
        guard rest.first == ";" else { return nil }
        var fields: [String: String] = [:]
        for field in rest.split(separator: ";") {
            let parts = field.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2 { fields[parts[0]] = parts[1] }
        }
        guard fields["format"] == "2", let engine = fields["engine"].flatMap(DriverID.init(rawValue:)) else {
            self = .unknownFormat
            return
        }
        self = .format2(Format2(
            engine: engine, server: fields["server"] ?? "unknown",
            consistency: fields["consistency"].flatMap(Consistency.init(rawValue:)) ?? .none
        ))
    }

    /// Reads the first line of `file`, which stays to be read.
    static func read(from file: ScriptFile) throws -> BackupFileHeader? {
        BackupFileHeader(firstLine: try firstLine(of: file))
    }

    /// Whether the end of `file` says what the checksum of its text is.
    static func recordsChecksum(_ file: ScriptFile) throws -> Bool {
        let line = try firstLine(of: file)
        return line.hasPrefix(start + ";") && line.contains(checksumField)
    }

    fileprivate static let checksumField = "; checksum=sha256"

    private static func firstLine(of file: ScriptFile) throws -> Substring {
        let head = try file.peek(headLength)
        let line = head.prefix { $0 != UInt8(ascii: "\n") }
        var text = Substring(decoding: line, as: UTF8.self)
        if text.first == "\u{FEFF}" { text = text.dropFirst() }
        return text
    }

    /// Nil for a file that is not a backup of this app, or cannot be read.
    public static func of(_ url: URL) -> BackupFileHeader? {
        guard let file = try? ScriptFile(url) else { return nil }
        return try? read(from: file)
    }

    /// Throws when the file at `url` says that it cannot be restored on
    /// `driver`. Reads only its start and its end, see `BackupCheck` for the
    /// rest. A file of another origin says nothing about itself and passes.
    public static func check(_ url: URL, for driver: DriverID) throws {
        let file = try ScriptFile(url)
        switch try read(from: file) {
        case nil, .format1: return
        case .unknownFormat: throw BackupFileError.unknownFormat
        case .format2(let header):
            guard family(header.engine) == family(driver) else { throw BackupFileError.otherEngine(header.engine) }
            // The end of a file that another program compressed cannot be
            // read without the rest.
            guard try file.isCompressed || BackupFileEnd(of: url).isComplete else { throw BackupFileError.incomplete }
        }
    }

    /// Whether a client of `driver` would cut the file at `url` in a way this
    /// app does not, or not read it: a backup in format 1 marks no end of a
    /// body, and the mysql client ends a statement at the first `;` in it.
    /// None of the clients reads a compressed file.
    public static func isUnsafeForClient(_ url: URL, of driver: DriverID) -> Bool {
        ScriptFile.isCompressed(url) || (driver == .mysql && of(url) == .format1)
    }

    /// Engines that read each other's files.
    private static func family(_ driver: DriverID) -> DriverID {
        driver == .libsql ? .sqlite : driver
    }

    /// Text of a server within one field of the line.
    static func fieldText(_ text: String) -> String {
        let field = text.prefix(100).map { $0.isNewline || $0 == ";" ? " " : String($0) }.joined().trimmingCharacters(in: .whitespaces)
        return field.isEmpty ? "unknown" : field
    }
}

extension BackupFileHeader.Format2 {
    var line: String {
        "-- BerryDB backup; format=2; engine=\(engine.rawValue); server=\(BackupFileHeader.fieldText(server)); "
            + "consistency=\(consistency.rawValue)\(BackupFileHeader.checksumField)\n"
    }
}

/// Why nothing of a backup was run.
public enum BackupFileError: Error, Equatable, Sendable {
    case unknownFormat
    case otherEngine(DriverID)
    /// The last line is missing.
    case incomplete
    /// The file does not match its checksum, or a compressed one is cut off.
    case damaged
}

/// The views, routines and triggers of a backup in format 1, for MySQL,
/// MariaDB and SQL Server.
///
/// The file has the tables with their rows first, then the views, then the
/// routines, then the triggers. Each definition follows a blank line and a
/// heading, `-- PROCEDURE: name`, and nothing marks its end other than the
/// next heading. So from the first such heading on, all text up to the next
/// one is one statement, whatever `;` it holds.
///
/// A body can hold a line that looks like a heading. Taking it for one would
/// cut the body, and passing over a real one would put the next object into
/// it, so the reader stops unless every heading is followed by the definition
/// it names.
struct Format1BackupModules {
    struct Heading: Equatable {
        let kind: String

        /// An object whose definition can hold a `;`, or, for a view, comes
        /// after the tables too.
        var isModule: Bool { ["VIEW", "FUNCTION", "PROCEDURE", "TRIGGER"].contains(kind) }
    }

    private struct Block {
        let heading: Heading
        let headingLine: Int
        var text: [UInt8] = []
        var textLine: Int
        var textOffset: Int
    }

    private static let newline = UInt8(ascii: "\n")

    private let syntax: SQLStreamReader.Syntax
    private var lineNumber: Int
    private var byteOffset: Int
    private var line: [UInt8] = []
    private var isAfterBlankLine = true
    private var current: Block?
    /// Held back until the heading that ended it has proved to be one.
    private var waiting: SQLStreamStatement?

    /// `lineNumber` and `byteOffset` are those of the first heading, which is
    /// the first line to feed.
    init(lineNumber: Int, byteOffset: Int, syntax: SQLStreamReader.Syntax) {
        self.lineNumber = lineNumber
        self.byteOffset = byteOffset
        self.syntax = syntax
    }

    static func heading(_ line: some Collection<UInt8>) -> Heading? {
        guard line.starts(with: "-- ".utf8) else { return nil }
        let kind = String(decoding: line.dropFirst(3).prefix { $0 != UInt8(ascii: ":") }.prefix(10), as: UTF8.self)
        guard ["TABLE", "VIEW", "FUNCTION", "PROCEDURE", "TRIGGER", "INDEX", "Data"].contains(kind),
              line.dropFirst(3 + kind.utf8.count).starts(with: ": ".utf8) else { return nil }
        return Heading(kind: kind)
    }

    mutating func feed(_ bytes: [UInt8], into output: inout [SQLStreamStatement]) throws {
        var rest = bytes[...]
        while let end = rest.firstIndex(of: Self.newline) {
            line.append(contentsOf: rest[...end])
            rest = rest[(end + 1)...]
            try readLine(into: &output)
        }
        line.append(contentsOf: rest)
    }

    mutating func finish(into output: inout [SQLStreamStatement]) throws {
        if !line.isEmpty { try readLine(into: &output) }
        try closeBlock(into: &output)
        if let waiting { output.append(waiting) }
        waiting = nil
    }

    private mutating func readLine(into output: inout [SQLStreamStatement]) throws {
        defer {
            byteOffset += line.count
            lineNumber += 1
            line.removeAll(keepingCapacity: true)
        }
        if isAfterBlankLine, let heading = Self.heading(line) {
            guard heading.isModule else { throw SQLStreamError.damagedBackup(lineNumber: lineNumber) }
            try closeBlock(into: &output)
            current = Block(heading: heading, headingLine: lineNumber, textLine: lineNumber + 1, textOffset: byteOffset + line.count)
            isAfterBlankLine = false
            return
        }
        isAfterBlankLine = line.allSatisfy { $0 == 0x20 || (0x09...0x0D).contains($0) }
        current?.text.append(contentsOf: line)
    }

    private mutating func closeBlock(into output: inout [SQLStreamStatement]) throws {
        guard let block = current else { return }
        current = nil
        guard let text = String(validating: block.text, as: UTF8.self) else {
            throw SQLStreamError.invalidEncoding(
                byteOffset: block.textOffset + (MySQLBinaryLiterals.firstInvalidUTF8Index(block.text[...]) ?? 0)
            )
        }
        var definition = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Nothing under the heading: there was no definition to write.
        guard !definition.isEmpty else { return }
        // The backup ended every definition with a `;`.
        guard definition.hasSuffix(";"), defines(block.heading.kind, in: definition) else {
            throw SQLStreamError.damagedBackup(lineNumber: block.headingLine)
        }
        // It added none to one that had its own, which SQL Server keeps as
        // part of the text; that of MySQL has none.
        if syntax == .mysql { definition.removeLast() }
        if let waiting { output.append(waiting) }
        waiting = SQLStreamStatement(sql: definition, lineNumber: block.textLine, byteOffset: block.textOffset)
    }

    /// Whether `definition` starts with CREATE and names an object of this
    /// kind before its columns, parameters or body.
    private func defines(_ kind: String, in definition: String) -> Bool {
        let bytes = Array(definition.utf8)
        var words = ScriptWordReader()
        var found: [String] = []
        var index = 0

        func skip(to end: [UInt8], from start: Int) -> Int {
            var position = start
            while position < bytes.count, !bytes[position...].starts(with: end) { position += 1 }
            return position + end.count
        }

        /// Block comments nest in SQL Server only.
        func skipBlockComment(from start: Int) -> Int {
            var position = start, depth = 1
            while position < bytes.count {
                if bytes[position...].starts(with: "*/".utf8) {
                    position += 2
                    depth -= 1
                    if depth == 0 { break }
                } else if syntax == .sqlserver, bytes[position...].starts(with: "/*".utf8) {
                    position += 2
                    depth += 1
                } else {
                    position += 1
                }
            }
            return position
        }

        while index < bytes.count, found.count < 40 {
            let byte = bytes[index]
            var word: String?
            switch byte {
            case UInt8(ascii: "-"), UInt8(ascii: "/"), UInt8(ascii: "#"):
                word = words.end()
                switch SQLScriptSplitter.commentOpening(in: bytes, at: index, syntax: syntax, isFinal: true) {
                case .line: index = skip(to: [Self.newline], from: index)
                case .block: index = skipBlockComment(from: index + 2)
                case .none, .undecided: index += 1
                }
            case UInt8(ascii: "`"), UInt8(ascii: "'"), UInt8(ascii: "\""):
                word = words.end()
                index = skip(to: [byte], from: index + 1)
            case UInt8(ascii: "("):
                word = words.end()
                index = bytes.count
            default:
                word = words.read(byte)
                index += 1
            }
            guard let word else { continue }
            found.append(word)
            guard found.first == "create", word != "as", word != "begin" else { return false }
            if word == kind.lowercased() || (word == "proc" && kind == "PROCEDURE") { return true }
        }
        return false
    }
}
