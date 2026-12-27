import BerryDriverKit
import Foundation

/// A SQL file that psql, mysql or sqlite3 is to run, read once to its end
/// before the program starts. The programs know commands of their own next to
/// SQL, some of which start other programs or open files. A script needs only
/// the ones that choose the database or the character set, and can do without
/// those that change what is printed. Any other is refused with its line,
/// while nothing has run yet.
///
/// The program is started with these commands switched off as well, see
/// `SQLCLIImporter.buildArguments`, so what runs does not rest on this reader
/// finding every one.
struct ClientScript: Equatable, Sendable {
    /// A part of the file that the program gets in another form.
    struct Edit: Equatable, Sendable {
        var range: Range<Int>
        /// The command psql runs there, nil where `sql` takes the place.
        let command: String?
        /// Empty for a line that is left out.
        var sql = ""

        /// psql takes a command only outside its restricted mode, which
        /// `key` ends and starts again. Each is on a line of its own: psql
        /// drops the rest of a line whose command failed.
        func text(key: String) -> String {
            guard let command else { return sql }
            return "\\unrestrict \(key)\n\(command)\n\\restrict \(key)"
        }
    }

    let url: URL
    private(set) var edits: [Edit] = []
    /// What the statements do that is asked about at every level, such as
    /// dropping an account. The estimate for the question reads only the
    /// start of a large file.
    private(set) var alwaysAsked: Set<WriteEffect> = []
    /// The size of the file and the time it was changed, in milliseconds.
    private let version: [Int]

    /// More edits than a dump of a whole server has, and few enough to hold.
    private static let mostEdits = 100_000

    init(reading url: URL, for executable: CLIExecutable) throws {
        self.url = url
        version = Self.version(of: url)
        let syntax: SQLStreamReader.Syntax
        switch executable {
        case .psql: syntax = .postgres
        case .mysql: syntax = .mysql
        case .sqlite3: syntax = .sqlite
        case .pg_restore: return
        }
        let file = try ScriptFile(url)
        var splitter = SQLScriptSplitter(syntax: syntax, findsClientCommands: true)
        var found: [SQLStreamStatement] = []
        var isAtEnd = false
        while !isAtEnd {
            try Task.checkCancellation()
            let chunk = try file.read()
            isAtEnd = chunk.isEmpty
            if isAtEnd { try splitter.finish(into: &found) } else { try splitter.feed(chunk, into: &found) }
            for statement in found {
                try check(statement, for: executable)
                noteWhatIsAlwaysAsked(statement.sql, for: executable)
            }
            found.removeAll(keepingCapacity: true)
        }
    }

    /// Whether the file is still the one that was read.
    var isUnchanged: Bool { version == Self.version(of: url) }

    private static func version(of url: URL) -> [Int] {
        // The values of a link are those of the link itself.
        var fresh = url.resolvingSymlinksInPath()
        fresh.removeAllCachedResourceValues()
        let values = try? fresh.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let changed = values?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
        return [values?.fileSize ?? 0, Int(changed * 1000)]
    }

    private mutating func noteWhatIsAlwaysAsked(_ sql: String, for executable: CLIExecutable) {
        // SQLite has no accounts and no other sessions.
        guard executable != .sqlite3, !sql.hasPrefix("\\"), !Self.rowWords.contains(Self.firstWord(of: sql)) else { return }
        for operation in DangerGuard.classify(sql, driver: executable == .psql ? .postgres : .mysql)
        where ProtectionGate.ask(for: operation, policy: Self.askingNever) != nil {
            alwaysAsked.insert(operation.effect)
        }
    }

    private static let askingNever = ProtectionPolicy(ConnectionProtection(confirmation: .never), softDeletionConfirms: false)

    /// Statements that fill tables or choose settings. A dump can hold
    /// millions of them, and reading each closely takes longer than the rest
    /// of the check.
    private static let rowWords: Set<String> = ["insert", "replace", "copy", "set"]

    // MARK: Commands

    private mutating func check(_ statement: SQLStreamStatement, for executable: CLIExecutable) throws {
        let sql = statement.sql
        let isCommand: Bool
        switch executable {
        case .psql:
            guard sql.hasPrefix("\\") else { return }
            isCommand = !addEdit(for: statement)
        case .mysql:
            if let delimiter = statement.delimiter, edits.count < Self.mostEdits {
                // `\G` asks for another layout of rows that nobody reads.
                let range = statement.byteOffset..<(statement.byteOffset + sql.utf8.count)
                edits.append(Edit(range: range, command: nil, sql: delimiter))
                return
            }
            let word = Self.firstWord(of: sql)
            isCommand = sql.hasPrefix("\\") || Self.mysqlCommands.contains(word)
            if word == "use", Self.runsIntoTheNextLine(sql) {
                throw ExternalToolError.unendedUse(line: statement.lineNumber)
            }
        case .sqlite3:
            isCommand = sql.hasPrefix(".")
                && !Self.sqliteOutputCommands.contains(sql.prefix { !$0.isWhitespace }.lowercased())
            // `-safe` refuses both, and VACUUM attaches a database as well
            // (seen with sqlite3 3.54.0). The statements before would stay.
            let word = Self.firstWord(of: sql)
            if word == "vacuum" || word == "attach" {
                throw ExternalToolError.clientStatement(word.uppercased(), of: executable, line: statement.lineNumber)
            }
        case .pg_restore:
            isCommand = false
        }
        guard isCommand else { return }
        let name = String(sql.prefix(40).prefix { !$0.isWhitespace })
        throw ExternalToolError.clientCommand(name, of: executable, line: statement.lineNumber)
    }

    /// The ASCII letters that `sql` starts with. Read as bytes, because a
    /// script can hold millions of statements.
    private static func firstWord(of sql: String) -> String {
        let letters = sql.utf8.prefix { (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0 | 0x20) }
        return String(decoding: letters, as: UTF8.self).lowercased()
    }

    /// Commands of mysql that are written as a word and that no SQL statement
    /// starts with
    /// (https://dev.mysql.com/doc/refman/8.4/en/mysql-commands.html).
    private static let mysqlCommands: Set<String> = ["source", "system", "tee", "notee", "pager", "nopager", "edit"]

    /// Whether SQL follows the line of `USE shop`. mysql ends the command
    /// there when a person types it, and with `--binary-mode`, or in this
    /// app, only a delimiter ends it. After `DELIMITER //` a `USE shop;` is
    /// sent together with what follows, which the server runs one by one
    /// (seen with the clients of mysql 8.4.13 and mariadb 11.8.10).
    private static func runsIntoTheNextLine(_ sql: String) -> Bool {
        let lines = sql.split(maxSplits: 1, whereSeparator: \.isNewline)
        guard lines.count == 2,
              lines[0].wholeMatch(of: #/[A-Za-z]+\s+(?:`[^`]+`|[^\s`;]+)\s*(?:(?:#|--).*)?/#) != nil
        else { return false }
        // Comments may stand between the name and the delimiter.
        return SQLLexer.lex(String(lines[1]), driver: .mysql).statements.contains { !$0.tokens.isEmpty }
    }

    /// Commands of sqlite3 that change only what it prints or how long it
    /// waits for a lock (https://www.sqlite.org/cli.html). It takes `.header`
    /// for `.headers` (seen with sqlite3 3.54.0).
    private static let sqliteOutputCommands: Set<String> = [
        ".print", ".echo", ".headers", ".header", ".mode", ".timer", ".bail", ".changes", ".width", ".nullvalue", ".separator",
        ".timeout",
    ]

    /// Commands of psql that change only what it prints
    /// (https://www.postgresql.org/docs/current/app-psql.html), which nobody
    /// reads here.
    private static let psqlOutputCommands: Set<String> = [
        "\\echo", "\\qecho", "\\warn", "\\timing", "\\pset", "\\x", "\\t", "\\a",
    ]
    /// The same for `\set`. Whether an error ends the run is chosen in the
    /// app, so ON_ERROR_STOP of the file has no say.
    private static let psqlOutputVariables: Set<String> = ["ON_ERROR_STOP", "QUIET", "ECHO", "VERBOSITY"]

    /// Whether psql can do without `line`. A backslash starts a second command
    /// and a backquote a program, except in quotes (seen with psql 16.16).
    /// Neither is left out without a word.
    private static func changesOnlyOutput(_ line: String) -> Bool {
        let words = line.split(maxSplits: 2, whereSeparator: \.isWhitespace).map(String.init)
        guard let command = words.first else { return false }
        let isOutput = psqlOutputCommands.contains(command)
            || (command == "\\set" && words.count > 1 && psqlOutputVariables.contains(words[1]))
        guard isOutput else { return false }
        let unquoted = line.dropFirst().replacing(#/'(?:[^'\\]|\\.)*'|"[^"]*"/#, with: "")
        return !unquoted.contains { $0 == "\\" || $0 == "`" }
    }

    /// Notes what psql gets instead of `statement`; false for a command that
    /// is not run from a file. The brackets of `\restrict` and `\unrestrict`
    /// that pg_dump writes are left out: psql is in that mode for the whole
    /// file already, and refuses both under another key.
    private mutating func addEdit(for statement: SQLStreamStatement) -> Bool {
        let line = statement.sql
        // A character that is not UTF-8 was replaced, so the length differs.
        guard edits.count < Self.mostEdits, !line.contains("\u{FFFD}") else { return false }
        var range = statement.byteOffset..<(statement.byteOffset + line.utf8.count)
        let previous = edits.last.flatMap { $0.range.upperBound + 1 == range.lowerBound ? $0 : nil }
        if line.wholeMatch(of: #/\\(?:un)?restrict\s+[A-Za-z0-9]+\s*/#) != nil {
            // The three lines of a `\connect` take the place of the ones that
            // pg_dump writes around it, so the line numbers in the messages
            // of psql stay those of the file.
            if let previous, previous.command != nil {
                edits[edits.count - 1].range = previous.range.lowerBound..<range.upperBound
            } else {
                edits.append(Edit(range: range, command: nil))
            }
            return true
        }
        if Self.changesOnlyOutput(line) {
            edits.append(Edit(range: range, command: nil))
            return true
        }
        guard Self.choosesDatabaseOrCharacterSet(line) else { return false }
        if let previous, previous.command == nil {
            edits.removeLast()
            range = previous.range.lowerBound..<range.upperBound
        }
        edits.append(Edit(range: range, command: line.trimmingCharacters(in: .whitespacesAndNewlines)))
        return true
    }

    /// Whether `line` goes to another database of the same server:
    /// `\c shop`, and for a name with other characters what pg_dump writes,
    /// `\encoding SQL_ASCII` and `\connect -reuse-previous=on "dbname='my
    /// shop'"` (seen with pg_dump 19.0). A host, a port, a user or a variable
    /// is none of them.
    ///
    /// Or `line` names the character set of the file, one in which every
    /// byte below 128 is the ASCII character. In others, such as SJIS, a
    /// backslash can be half of a character
    /// (https://www.postgresql.org/docs/current/multibyte.html).
    private static func choosesDatabaseOrCharacterSet(_ line: String) -> Bool {
        let plainName = #/\\c(?:onnect)?\s+(?:[A-Za-z0-9_][A-Za-z0-9_.$-]*;*|"[^"=:\\'`]+")\s*/#
        let anyName = #/\\connect\s+-reuse-previous=on\s+"dbname='(?:[^'"\\]|\\['\\]|"")*'"\s*/#
        let encoding = #/\\encoding\s+'?(?:SQL_ASCII|UTF-?8|UNICODE|LATIN\d+|WIN125\d)'?\s*/#.ignoresCase()
        return line.wholeMatch(of: plainName) != nil || line.wholeMatch(of: anyName) != nil
            || line.wholeMatch(of: encoding) != nil
    }

    // MARK: Handing over

    /// Writes the file with its edits to `output`, a part at a time.
    func write(to output: FileHandle, key: String) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var offset = 0
        for edit in edits {
            try Self.copy(edit.range.lowerBound - offset, from: file, to: output)
            try output.write(contentsOf: Data(edit.text(key: key).utf8))
            offset = edit.range.upperBound
            try file.seek(toOffset: UInt64(offset))
        }
        try Self.copy(.max, from: file, to: output)
    }

    /// Copies `count` bytes, or what there is until the end of the file.
    private static func copy(_ count: Int, from file: FileHandle, to output: FileHandle) throws {
        var remaining = count
        while remaining > 0 {
            // FileHandle hands out autoreleased data, which a long loop would
            // otherwise keep until it ends.
            let copied = try autoreleasepool {
                let part = try file.read(upToCount: min(remaining, 65536)) ?? Data()
                try output.write(contentsOf: part)
                return part.count
            }
            if copied == 0 { return }
            remaining -= copied
        }
    }
}
