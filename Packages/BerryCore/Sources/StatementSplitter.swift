import BerryDriverKit
import Foundation

/// Cuts the text of an editor into the statements to send, for a run of all
/// of it, of the selection or of the statement at the caret. The drivers run
/// one statement per execute, and a T-SQL batch as one.
///
/// `SQLScriptSplitter` reads the text by the rules that also restore a file,
/// so a routine or a trigger is one statement, and a `GO` or `DELIMITER` line
/// ends statements without being one. Where those rules cannot tell the end
/// of a body, or the text asks for what only a command line client does, an
/// `SQLStreamError` says so and nothing after that place is a statement.
public enum StatementSplitter {
    public struct Statement: Equatable, Sendable {
        public let sql: String
        /// Range in the original script (UTF-16 offsets, matching NSText*).
        public let range: NSRange
        /// How often its batch runs, by the count after `GO`. For a run the
        /// statement is there once for each time.
        public internal(set) var repeats = 1
    }

    /// The statements of `script`. With no `driver`, by the rules the
    /// engines without a script format of their own share.
    /// - Parameter listsRounds: false for a text that is only read. A
    ///   repeated statement is there once then, since 10,000 rounds are too
    ///   much to list after each pause in typing.
    public static func split(_ script: String, driver: DriverID? = nil, listsRounds: Bool = true) throws -> [Statement] {
        try Reading(script, driver: driver, listsRounds: listsRounds).allStatements()
    }

    /// The statements of the part of `script` in `selection`. The part is
    /// read by itself, so a selected piece of a body runs as it is; only the
    /// delimiter that a line above it chose still counts.
    public static func split(selection: NSRange, of script: String, driver: DriverID?) throws -> [Statement] {
        let text = script as NSString
        let part = text.substring(with: selection)
        let before = text.substring(to: selection.location)
        let line = before.utf8.reduce(1) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
        var reading = Reading(part, driver: driver, firstLine: line)
        if driver == .mysql, let delimiter = delimiter(after: before) {
            let marked = Reading(part, driver: driver, firstLine: line, delimiter: delimiter)
            if marked.hasReadOtherDelimiter {
                reading = marked
            } else if case .unmarkedBody? = reading.refusal {
                reading = marked
            }
        }
        return try reading.allStatements().map {
            Statement(
                sql: $0.sql, range: NSRange(location: selection.location + $0.range.location, length: $0.range.length),
                repeats: $0.repeats
            )
        }
    }

    /// The statement at the cursor. Falls back to the last statement before
    /// the cursor when it sits between statements. Throws when the cursor is
    /// past the place up to which the script can be cut. Statements that a
    /// run sends together, because one needs a variable of another, are taken
    /// one by one here, and one of a repeated batch runs once.
    public static func statement(at utf16Cursor: Int, in script: String, driver: DriverID? = nil) throws -> Statement? {
        try CaretStatements(script, driver: driver).statement(at: utf16Cursor)
    }

    /// The statements of a script that a cursor can stand in, for a cursor
    /// that moves while the script stays the same.
    public struct CaretStatements: Sendable {
        private let script: String
        private let reading: Reading

        public init(_ script: String, driver: DriverID?) {
            self.script = script
            reading = Reading(script, driver: driver, isForCaret: true, listsRounds: false)
        }

        /// See `StatementSplitter.statement(at:in:driver:)`.
        public func statement(at utf16Cursor: Int) throws -> Statement? {
            if let refusal = reading.refusal {
                let end = min(reading.statements.last?.range.upperBound ?? 0, utf16Cursor)
                let passed = (script as NSString).substring(with: NSRange(location: end, length: utf16Cursor - end))
                let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ";"))
                if reading.statements.isEmpty || !passed.trimmingCharacters(in: separators).isEmpty { throw refusal }
            }
            let found = StatementSplitter.statement(at: utf16Cursor, among: reading.statements)
            return found.map { Statement(sql: $0.sql, range: $0.range) }
        }
    }

    /// The statement being typed at the cursor, for completion: inside the
    /// body of a routine, the statement of the body. Reads no further than
    /// the cursor needs, since this runs while the user types.
    static func statementBeingTyped(at utf16Cursor: Int, in script: String, driver: DriverID?) -> Statement? {
        let bytes = Data(script.utf8)
        var splitter = SQLScriptSplitter(
            editorText: syntax(for: driver), isTyping: true, backslashEscapes: driver == .mysql
        )
        // In UTF-8 the cursor is at least as far as in UTF-16.
        let chunkLength = 1 << 16
        var read: [SQLStreamStatement] = []
        var offset = 0
        do {
            while offset < bytes.count {
                let end = min(offset + chunkLength, bytes.count)
                try splitter.feed(bytes[offset..<end], into: &read)
                offset = end
                guard let last = read.last, sourceRange(of: last).upperBound >= utf16Cursor else { continue }
                let statements = located(read, in: bytes)
                if statements.last.map({ $0.range.upperBound >= utf16Cursor }) == true {
                    return statement(at: utf16Cursor, among: statements)
                }
            }
            try splitter.finish(into: &read)
        } catch {
            // A client command that is not typed to its end.
        }
        return statement(at: utf16Cursor, among: located(read, in: bytes))
    }

    private static func statement(at utf16Cursor: Int, among all: [Statement]) -> Statement? {
        all.first { NSLocationInRange(utf16Cursor, $0.range) || utf16Cursor == $0.range.upperBound }
            ?? all.last { $0.range.upperBound <= utf16Cursor } ?? all.first
    }

    // MARK: Reading

    private struct Reading {
        private(set) var statements: [Statement]
        /// Why the text after the last of `statements` is not cut.
        private(set) var refusal: SQLStreamError?
        private(set) var hasReadOtherDelimiter: Bool

        init(
            _ script: String, driver: DriverID?, isForCaret: Bool = false, listsRounds: Bool = true,
            firstLine: Int = 1, delimiter: [UInt8] = [UInt8(ascii: ";")]
        ) {
            let bytes = Data(script.utf8)
            func read(backslashEscapes: Bool) -> (Reading, endsInsideString: Bool) {
                var splitter = SQLScriptSplitter(
                    editorText: syntax(for: driver), isForCaret: isForCaret, listsRounds: listsRounds,
                    backslashEscapes: backslashEscapes, delimiter: delimiter, firstLine: firstLine
                )
                var found: [SQLStreamStatement] = []
                var refusal: SQLStreamError?
                do {
                    try splitter.feed(bytes, into: &found)
                    try splitter.finish(into: &found)
                } catch {
                    refusal = error as? SQLStreamError ?? .unfinishedStatement(lineNumber: firstLine)
                }
                let reading = Reading(
                    statements: located(found, in: bytes), refusal: refusal,
                    hasReadOtherDelimiter: splitter.hasReadOtherDelimiter
                )
                return (reading, splitter.endedInsideString)
            }
            let (reading, endsInsideString) = read(backslashEscapes: driver == .mysql)
            self = reading
            // `SELECT 'C:\'; SELECT 2` is written for a MySQL session under
            // NO_BACKSLASH_ESCAPES. Its mode is not known here, but by the
            // default one the text has a string without an end.
            guard driver == .mysql, endsInsideString, bytes.contains(UInt8(ascii: "\\")) else { return }
            let (other, isStillInside) = read(backslashEscapes: false)
            if !isStillInside { self = other }
        }

        private init(statements: [Statement], refusal: SQLStreamError?, hasReadOtherDelimiter: Bool) {
            self.statements = statements
            self.refusal = refusal
            self.hasReadOtherDelimiter = hasReadOtherDelimiter
        }

        func allStatements() throws -> [Statement] {
            if let refusal { throw refusal }
            return statements
        }
    }

    private static func syntax(for driver: DriverID?) -> SQLStreamReader.Syntax {
        driver.map(SQLStreamReader.Syntax.init(driver:)) ?? .standard
    }

    /// The delimiter in force after `script`, nil when it is `;`.
    private static func delimiter(after script: String) -> [UInt8]? {
        var splitter = SQLScriptSplitter(editorText: .mysql, isTyping: true)
        var read: [SQLStreamStatement] = []
        do {
            try splitter.feed(Data(script.utf8), into: &read)
            try splitter.finish(into: &read)
        } catch {
            // The last delimiter that could be read counts.
        }
        return splitter.delimiter == [UInt8(ascii: ";")] ? nil : splitter.delimiter
    }

    /// Where a statement stands in the UTF-8 text, the comments before it
    /// included.
    private static func sourceRange(of statement: SQLStreamStatement) -> Range<Int> {
        (statement.commentOffset ?? statement.byteOffset)..<(statement.byteOffset + statement.sql.utf8.count)
    }

    /// `read` with the comments before each statement, and with its place in
    /// UTF-16, counted in one pass over the text.
    private static func located(_ read: [SQLStreamStatement], in bytes: Data) -> [Statement] {
        bytes.withUnsafeBytes { bytes in
            var statements: [Statement] = []
            statements.reserveCapacity(read.count)
            var position = 0, utf16Position = 0
            func advance(to end: Int) -> Int {
                for byte in bytes[position..<end] {
                    // A character starts at any byte but a continuation, and
                    // takes two units when it has four bytes.
                    if byte & 0xC0 != 0x80 { utf16Position += byte >= 0xF0 ? 2 : 1 }
                }
                position = end
                return utf16Position
            }
            // The rounds of a batch stand in the same place.
            var repeated: [Int: Statement] = [:]
            for statement in read {
                if let known = repeated[statement.byteOffset] {
                    statements.append(known)
                    continue
                }
                var range = sourceRange(of: statement)
                var sql = statement.commentOffset == nil ? statement.sql : String(decoding: bytes[range], as: UTF8.self)
                if let last = bytes[range].last, last >= 0x80 {
                    let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
                    range = range.lowerBound..<(range.lowerBound + trimmed.utf8.count)
                    sql = trimmed
                }
                let start = advance(to: range.lowerBound)
                let end = advance(to: range.upperBound)
                let found = Statement(sql: sql, range: NSRange(location: start, length: end - start), repeats: statement.repeats)
                if statement.repeats > 1 { repeated[statement.byteOffset] = found }
                statements.append(found)
            }
            return statements
        }
    }
}
