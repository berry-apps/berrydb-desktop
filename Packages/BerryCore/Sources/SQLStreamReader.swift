import BerryDriverKit
import Foundation

public struct SQLStreamStatement: Sendable, Equatable {
    public let sql: String
    public let lineNumber: Int
    public let byteOffset: Int
    /// Where the comments before the statement start, for the text of an
    /// editor in a syntax whose reader leaves them out of `sql`.
    var commentOffset: Int?
    /// Set for `\g` and `\G` of mysql, which end a statement: the delimiter
    /// in force there, which ends it as well.
    var delimiter: String?
    /// How often its batch runs, by the count after `GO`. The reader hands
    /// the statements of the batch out that often.
    public internal(set) var repeats = 1

    public init(sql: String, lineNumber: Int, byteOffset: Int) {
        self.sql = sql
        self.lineNumber = lineNumber
        self.byteOffset = byteOffset
    }
}

public enum SQLStreamError: Error, LocalizedError, Sendable, Equatable {
    case invalidEncoding(byteOffset: Int)
    /// `COPY … FROM stdin`, whose rows follow in the script for the client
    /// to send through the COPY protocol rather than as SQL. pg_dump writes
    /// table data this way unless run with `--inserts` or `--column-inserts`
    /// (https://www.postgresql.org/docs/current/app-pgdump.html).
    case copyFromStandardInput(lineNumber: Int)
    /// A psql meta-command other than the ones a plain pg_dump brackets
    /// its output with.
    case psqlCommand(String, lineNumber: Int)
    /// A mysql `DELIMITER` command without a string, or with one holding a
    /// backslash. The mysql client reports the same errors and keeps the
    /// previous delimiter; the import stops instead, as the statements after
    /// it were written for the new one.
    case delimiterWithoutString(lineNumber: Int)
    case delimiterWithBackslash(lineNumber: Int)
    /// A `DELIMITER` line in the middle of a statement of an editor. The
    /// statement before it has no terminator, and the line would be sent to
    /// the server as part of it.
    case delimiterInsideStatement(lineNumber: Int)
    /// The script ends inside a string, a quoted name, a comment or a body.
    /// What it holds of the statement may read as something else than what
    /// was written, so it is not sent.
    case unfinishedStatement(lineNumber: Int)
    /// A `;` inside the body of a routine, trigger or event whose end the
    /// script does not mark. The rest of the body would run as statements.
    case unmarkedBody(lineNumber: Int)
    /// `GO` with a count that is 0 or above `TransactSQLBatch.mostRepeats`,
    /// that makes more than `TransactSQLBatch.mostStatements` of the batch,
    /// or that comes after a batch too long to hold until its `GO`
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/sql-server-utilities-statements-go).
    case batchCount(String, lineNumber: Int)
    /// Something other than a count and a comment follows `GO` on its line.
    /// Taken for a part of the statement, `GO` can be the alias of a column,
    /// and the next batch then becomes part of the procedure before it
    /// without an error.
    case batchSeparatorLine(lineNumber: Int)
    /// A batch too long to hold, whose first statements have been sent on
    /// their own, goes on with a statement that has to share a batch with
    /// them, or to start one.
    case batchTooLong(lineNumber: Int)
    /// A heading in a backup of an earlier version of this app that is not
    /// followed by the object it names.
    case damagedBackup(lineNumber: Int)

    public var errorDescription: String? {
        switch self {
        case .invalidEncoding(let byteOffset):
            return "Invalid UTF-8 encoding encountered at byte offset \(byteOffset)"
        case .copyFromStandardInput(let lineNumber):
            return "Line \(lineNumber): COPY … FROM stdin reads its rows from the client, which this import cannot send. "
                + "Statements before this line have already run, or were rolled back if the import uses a single transaction. "
                + "Dump with pg_dump --inserts, or restore this file with psql."
        case .delimiterWithoutString(let lineNumber):
            return "Line \(lineNumber): DELIMITER needs the new delimiter after it."
        case .delimiterWithBackslash(let lineNumber):
            return "Line \(lineNumber): a delimiter set with DELIMITER cannot hold a backslash."
        case .delimiterInsideStatement(let lineNumber):
            return "Line \(lineNumber): the statement before this DELIMITER line is not ended."
        case .unfinishedStatement(let lineNumber):
            return "Line \(lineNumber): the file ends in the middle of this statement. It may have been cut off."
        case .unmarkedBody(let lineNumber):
            return "Line \(lineNumber): the file does not mark where the body of this routine ends, so part of it could run as "
                + "statements of its own. In a MySQL or MariaDB file, put DELIMITER ;; before it and ;; after it. "
                + "A file of another database engine cannot be used here."
        case .batchCount(let count, let lineNumber):
            return "Line \(lineNumber): GO \(count) cannot be run. A batch can be repeated up to 10,000 times if it is shorter "
                + "than 1 MB, and all its rounds together can have at most 1,000,000 statements."
        case .batchSeparatorLine(let lineNumber):
            return "Line \(lineNumber): GO ends a batch only on a line of its own, with nothing after it but a count or a comment."
        case .batchTooLong(let lineNumber):
            return "Line \(lineNumber): this statement needs a batch of its own. Put GO on a line before it."
        case .damagedBackup(let lineNumber):
            return "Line \(lineNumber): the backup is damaged or was changed: the object named here does not follow, or is not complete."
        case .psqlCommand(let name, let lineNumber):
            let refusal = "Line \(lineNumber): \\\(name) is a psql command, not SQL, and this import cannot run it. "
            // pg_dump --create and pg_dumpall switch databases with \connect
            // (https://www.postgresql.org/docs/current/app-pgdump.html).
            if name == "connect" || name == "c" {
                return refusal + "Dump a single database without --create, or restore this file with psql."
            }
            return refusal + "Restore this file with psql."
        }
    }
}

public enum SQLStreamReader {
    /// Lexical rules of the script being split.
    public enum Syntax: Sendable {
        /// `;` ends every statement, `$tag$ … $tag$` quotes a function body,
        /// and a backslash escapes the next character in a single-quoted
        /// string. Used for engines without a script format of their own.
        case standard
        /// PostgreSQL scripts as psql reads them: `$tag$ … $tag$` quotes a
        /// function body, a `;` inside the `BEGIN … END` body of `CREATE
        /// FUNCTION` or `CREATE PROCEDURE` does not end it, and a backslash is an ordinary character in a
        /// quoted string except in an `E'…'` string, or in any single-quoted
        /// string after `SET standard_conforming_strings = off`, which
        /// pg_dump writes when the source server has it off
        /// (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-STRINGS-ESCAPE).
        case postgres
        /// SQLite scripts as the sqlite3 shell reads them: no backslash
        /// escapes (https://www.sqlite.org/lang_expr.html#literal_values_constants_),
        /// and a `CREATE TRIGGER` body runs on to `; END;`, the rule of
        /// `sqlite3_complete` (https://www.sqlite.org/c3ref/complete.html),
        /// which `.dump` output relies on.
        case sqlite
        /// The rules the mysql command-line client applies to a script, which
        /// mysqldump and mariadb-dump output relies on: the client command
        /// `DELIMITER` changes the terminator, `#` starts a comment, a
        /// backslash escapes the next character in either kind of quoted
        /// string, and `$` is an identifier character, not a quote
        /// (https://dev.mysql.com/doc/refman/8.4/en/mysql-commands.html,
        /// https://dev.mysql.com/doc/refman/8.4/en/comments.html,
        /// https://dev.mysql.com/doc/refman/8.4/en/string-literals.html,
        /// https://dev.mysql.com/doc/refman/8.4/en/identifiers.html).
        case mysql
        /// SQL Server scripts as sqlcmd reads them: `GO` on a line of its own
        /// ends a batch, and a `;` does not
        /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/sql-server-utilities-statements-go).
        /// A batch of independent statements is handed out one by one, see
        /// `TransactSQLBatchWords`; any other is one statement. A backslash is
        /// an ordinary character, `[…]` quotes a name in which `]]` stands for
        /// `]`, and block comments nest
        /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/slash-star-comment-transact-sql).
        case sqlserver

        public init(driver: DriverID) {
            switch driver {
            case .postgres: self = .postgres
            case .sqlite, .libsql: self = .sqlite
            case .mysql: self = .mysql
            case .sqlserver: self = .sqlserver
            case .redis, .dynamodb, .mongodb, .qdrant, .elasticsearch: self = .standard
            }
        }
    }

    /// The statements of the script at `fileURL`, read `chunkSize` bytes at a
    /// time as the caller asks for the next statement. A statement is held in
    /// memory only once its terminator has been read, so the file is never
    /// read further ahead than the statement being executed.
    public static func statements(
        from fileURL: URL,
        syntax: Syntax,
        chunkSize: Int = 65536
    ) -> SQLStatementSequence {
        SQLStatementSequence(fileURL: fileURL, syntax: syntax, chunkSize: chunkSize)
    }
}

public struct SQLStatementSequence: AsyncSequence, Sendable {
    public typealias Element = SQLStreamStatement

    let fileURL: URL
    let syntax: SQLStreamReader.Syntax
    let chunkSize: Int

    public func makeAsyncIterator() -> Iterator {
        Iterator(reader: SQLFileStatementReader(fileURL: fileURL, syntax: syntax, chunkSize: chunkSize))
    }

    public struct Iterator: AsyncIteratorProtocol {
        let reader: SQLFileStatementReader

        public mutating func next() async throws -> SQLStreamStatement? {
            try await reader.next()
        }
    }
}

/// Owns the file handle so reading happens off the caller's actor, which is
/// the main actor for the import sheets.
actor SQLFileStatementReader {
    private let fileURL: URL
    private let chunkSize: Int
    private let syntax: SQLStreamReader.Syntax
    private var splitter: SQLScriptSplitter
    private var file: ScriptFile?
    private var ready: [SQLStreamStatement] = []
    private var readyIndex = 0
    private var reachedEnd = false
    /// Thrown once the statements split before it have been handed out.
    private var failure: (any Error)?

    init(fileURL: URL, syntax: SQLStreamReader.Syntax, chunkSize: Int) {
        self.fileURL = fileURL
        self.chunkSize = max(1, chunkSize)
        self.syntax = syntax
        self.splitter = SQLScriptSplitter(syntax: syntax)
    }

    func next() throws -> SQLStreamStatement? {
        while readyIndex == ready.count {
            if let failure {
                self.failure = nil
                throw failure
            }
            if reachedEnd { return nil }
            try Task.checkCancellation()
            ready.removeAll(keepingCapacity: true)
            readyIndex = 0
            do {
                if file == nil {
                    let file = try ScriptFile(fileURL)
                    self.file = file
                    if try BackupFileHeader.read(from: file) == .format1 {
                        splitter = SQLScriptSplitter(syntax: syntax, isFormat1Backup: true)
                    }
                }
                let chunk = try file?.read(upToCount: chunkSize) ?? Data()
                if chunk.isEmpty {
                    reachedEnd = true
                    file = nil
                    try splitter.finish(into: &ready)
                } else {
                    try splitter.feed(chunk, into: &ready)
                }
            } catch {
                reachedEnd = true
                failure = error
            }
        }
        defer { readyIndex += 1 }
        return ready[readyIndex]
    }
}

/// Splits a script into statements as its bytes arrive. Works on bytes
/// rather than decoded text: every character that ends a token is ASCII, and
/// no byte of a multi-byte UTF-8 sequence is, so a chunk boundary inside a
/// character needs no special handling and a statement is decoded only once
/// it is complete.
struct SQLScriptSplitter {
    private enum State: Equatable {
        case normal
        case singleQuote
        case doubleQuote
        case backtick
        /// A `[…]` identifier. In SQLite, `sqlite3_complete` reads it as one
        /// token up to the first `]` (src/complete.c).
        case bracket
        case lineComment
        case blockComment
        /// `bodyStart` is the offset in `statement` after the opening tag,
        /// where the closing tag may begin at the earliest.
        case dollarQuote(tag: [UInt8], bodyStart: Int)
    }

    /// What the statements are split for.
    enum Purpose {
        /// To run a file as it is read.
        case file
        /// To count the statements of a file.
        case count
        /// To run the text of an editor, which is held whole. A comment
        /// before a statement belongs to it, a text that ends inside a token
        /// is handed out for the server to refuse, and a T-SQL batch is cut
        /// as `TransactSQLStatementLinks` says.
        case editor
        /// To find the statement being typed in an editor. A body is cut
        /// into its statements as well.
        case completion
        /// To find the commands of psql, mysql or sqlite3 in a file that one
        /// of them is to run. Each command is handed out like a statement,
        /// also from the middle of one, which psql and mysql allow. Text that
        /// is not UTF-8 ends nothing here: the program converts it.
        case client
    }

    let syntax: SQLStreamReader.Syntax
    private let purpose: Purpose
    /// Set when the statements are never run. What a client
    /// would supply or act on is then passed over instead of ending the
    /// split: the rows after `COPY … FROM stdin` are skipped up to the line
    /// that ends them, and a psql meta-command is handed out as a statement
    /// of its own.
    private var skipsClientInput: Bool { purpose == .count || purpose == .completion || purpose == .client }
    private var isEditorText: Bool { purpose == .editor || purpose == .completion }
    /// Whether the statements before a `GO 5` are handed out five times.
    private let listsRounds: Bool
    /// Inside the rows that follow `COPY … FROM stdin`. A line holding only
    /// `\.` ends them
    /// (https://www.postgresql.org/docs/current/sql-copy.html).
    private var inCopyRows = false
    /// The bytes from here on belong to a row whose start was passed over.
    private var isInsideCopyRow = false
    /// No line ends between the start of the line being read and this offset
    /// in the file, so a long line is not searched again with every part.
    private var lineSearchedTo = 0
    private var pending: [UInt8] = []
    /// What waits for the next part, for the tests.
    var heldBytes: Int { pending.count }
    /// Absolute offset of `pending[0]` in the file.
    private var pendingOffset = 0
    private var statement: [UInt8] = []
    private var state: State = .normal
    /// What ends a statement, which `DELIMITER` changes in MySQL syntax.
    private(set) var delimiter: [UInt8] = [Byte.semicolon]
    /// Whether a delimiter other than `;` has ended a statement.
    private(set) var hasReadOtherDelimiter = false
    /// Whether the whole text ended inside a quoted string.
    private(set) var endedInsideString = false
    private var atStatementStart = true
    /// A comment before a statement's first token, which MySQL syntax does
    /// not keep, so a `DELIMITER` command after it is still recognized.
    private var inLeadingComment = false
    /// Where the comments before the next statement start.
    private var commentOffset: Int?
    /// Block comments open inside the current one, which only PostgreSQL
    /// (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-COMMENTS)
    /// and SQL Server syntax nest.
    private var commentDepth = 0
    /// Whether the client character set last chosen with `SET NAMES` is
    /// UTF-8. Under any other, a literal that is not UTF-8 holds text in that
    /// character set rather than binary data, and as a hex literal it would
    /// be stored wrongly without an error: `INSERT INTO t VALUES
    /// (X'636166E9')` after `SET NAMES latin1`, with the non-strict sql_mode
    /// a dump sets, stored 'caf' into a utf8mb4 column on MySQL 8.4.13 and
    /// 'caf?' on MariaDB 11.8.10.
    private var namesAreUTF8 = true
    /// Whether a backslash escapes the next character in the quoted string
    /// being read; decided when its opening quote is read.
    private var quoteTakesEscapes = false
    /// The PostgreSQL setting last chosen with `SET
    /// standard_conforming_strings`, on by default since PostgreSQL 9.1.
    private var standardConformingStrings = true
    private var sqliteStatement = SQLiteStatementEnd()
    private var postgresWords = PostgresStatementWords()
    private var sqlMode = MySQLSQLMode()
    private var routine = RoutineBodyWords()
    private var batch = TransactSQLBatch()
    /// What each batch of an editor starts with, nil when its statements are
    /// not sent.
    private let links: TransactSQLStatementLinks?
    /// Reads the routines of a backup in the first format, from the first
    /// one to the end of the file.
    private var format1Modules: Format1BackupModules?
    private let isFormat1Backup: Bool
    /// Whether a backslash escapes in a string of `Syntax.standard`.
    private let standardStringsTakeEscapes: Bool
    /// Something other than whitespace came before on the current line.
    private var lineHasText = false
    private var isAtFileStart = true
    private var lineNumber = 1
    private var statementLine = 1
    private var statementOffset = 0

    /// `isFormat1Backup` is for a file that starts as `BackupFileHeader.format1`
    /// does. Those of MySQL and SQL Server do not mark where a body ends other
    /// than by the heading of the next object.
    init(
        syntax: SQLStreamReader.Syntax, skipsClientInput: Bool = false, isFormat1Backup: Bool = false,
        findsClientCommands: Bool = false
    ) {
        self.syntax = syntax
        self.isFormat1Backup = isFormat1Backup && (syntax == .mysql || syntax == .sqlserver)
        purpose = findsClientCommands ? .client : skipsClientInput ? .count : .file
        links = nil
        standardStringsTakeEscapes = true
        listsRounds = true
    }

    /// Reads the text of an editor, or a part of it that starts on
    /// `firstLine` with `delimiter` in force. `backslashEscapes` is about
    /// strings in the MySQL and the standard syntax, and `isForCaret` about a
    /// T-SQL batch, see `TransactSQLStatementLinks`.
    init(
        editorText syntax: SQLStreamReader.Syntax, isTyping: Bool = false, isForCaret: Bool = false,
        listsRounds: Bool = true, backslashEscapes: Bool = true, delimiter: [UInt8] = [UInt8(ascii: ";")],
        firstLine: Int = 1
    ) {
        self.listsRounds = listsRounds
        self.syntax = syntax
        purpose = isTyping ? .completion : .editor
        isFormat1Backup = false
        standardStringsTakeEscapes = backslashEscapes
        sqlMode = MySQLSQLMode(noBackslashEscapes: !backslashEscapes)
        self.delimiter = delimiter
        lineNumber = firstLine
        statementLine = firstLine
        links = isTyping ? nil : TransactSQLStatementLinks(joinsOnlySyntax: isForCaret)
        batch = TransactSQLBatch(links: links)
    }

    mutating func feed(_ data: Data, into output: inout [SQLStreamStatement]) throws {
        pending.append(contentsOf: data)
        try scan(isFinal: false, into: &output)
    }

    mutating func finish(into output: inout [SQLStreamStatement]) throws {
        try scan(isFinal: true, into: &output)
        if format1Modules != nil {
            try format1Modules?.finish(into: &output)
            return
        }
        endedInsideString = state == .singleQuote || state == .doubleQuote
        guard skipsClientInput || isEditorText || !isUnfinished else {
            throw SQLStreamError.unfinishedStatement(
                lineNumber: atStatementStart ? lineNumber : syntax == .sqlserver ? batch.line ?? lineNumber : statementLine
            )
        }
        if syntax == .sqlserver { try endBatch(into: &output) } else { try flush(into: &output) }
    }

    /// Whether the bytes so far end inside a token or a body. A client sends
    /// what it has at the end of the file; for a file that was cut off, that
    /// can be a statement nobody wrote.
    private var isUnfinished: Bool {
        switch state {
        case .singleQuote, .doubleQuote, .backtick, .bracket, .blockComment, .dollarQuote: return true
        case .normal, .lineComment: break
        }
        switch syntax {
        case .sqlite: return sqliteStatement.isInsideTriggerBody
        case .postgres: return postgresWords.isInsideRoutineBody || postgresWords.isInsideParentheses
        case .standard, .mysql, .sqlserver: return false
        }
    }

    private enum Byte {
        static let semicolon = UInt8(ascii: ";")
        static let singleQuote = UInt8(ascii: "'")
        static let doubleQuote = UInt8(ascii: "\"")
        static let backtick = UInt8(ascii: "`")
        static let openBracket = UInt8(ascii: "[")
        static let closeBracket = UInt8(ascii: "]")
        static let backslash = UInt8(ascii: "\\")
        static let dash = UInt8(ascii: "-")
        static let hash = UInt8(ascii: "#")
        static let slash = UInt8(ascii: "/")
        static let star = UInt8(ascii: "*")
        static let bang = UInt8(ascii: "!")
        static let dollar = UInt8(ascii: "$")
        static let newline = UInt8(ascii: "\n")
        static let carriageReturn = UInt8(ascii: "\r")
        static let period = UInt8(ascii: ".")
        static let space = UInt8(ascii: " ")
        static let tab = UInt8(ascii: "\t")
        static let underscore = UInt8(ascii: "_")

        static func isWhitespace(_ byte: UInt8) -> Bool {
            byte == space || byte == tab || byte == newline || (0x0B...0x0D).contains(byte)
        }

        /// Characters of a dollar-quote tag. Bytes of multi-byte UTF-8
        /// sequences count as letters, as Postgres allows non-ASCII letters
        /// in identifiers.
        static func isTagCharacter(_ byte: UInt8) -> Bool {
            byte == underscore || byte >= 0x80
                || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
                || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
        }
    }

    private static let delimiterCommand = Array("delimiter".utf8)

    /// psql meta-commands pg_dump writes at the start and end of a plain
    /// dump (observed with pg_dump 18.7). They only stop psql from running
    /// any other meta-command in between
    /// (https://www.postgresql.org/docs/current/app-psql.html), and this
    /// reader runs none, so they are skipped.
    private static let pgDumpBrackets: Set<String> = ["restrict", "unrestrict"]

    /// Consumes as much of `pending` as can be decided without the bytes
    /// that have not arrived yet; the rest waits for the next chunk.
    private mutating func scan(isFinal: Bool, into output: inout [SQLStreamStatement]) throws {
        if isAtFileStart {
            // sqlcmd and SSMS can write a byte order mark. It is no part of
            // the first statement.
            let mark: [UInt8] = [0xEF, 0xBB, 0xBF]
            if pending.count < mark.count, !isFinal, mark.starts(with: pending) { return }
            isAtFileStart = false
            if pending.starts(with: mark) {
                pending.removeFirst(mark.count)
                pendingOffset = mark.count
            }
        }
        if format1Modules != nil {
            let bytes = pending
            pending.removeAll(keepingCapacity: true)
            pendingOffset += bytes.count
            try format1Modules?.feed(bytes, into: &output)
            return
        }
        let bytes = pending
        let count = bytes.count
        var index = 0

        /// Whether `bytes` from `index` start with `token`; nil when it cannot
        /// be decided until more bytes arrive.
        func hasPrefix(_ token: [UInt8], at index: Int) -> Bool? {
            for (offset, byte) in token.enumerated() {
                guard index + offset < count else { return isFinal ? false : nil }
                if bytes[index + offset] != byte { return false }
            }
            return true
        }

        scanning: while index < count {
            let byte = bytes[index]

            if inCopyRows {
                guard let lineEnd = bytes[index...].firstIndex(of: Byte.newline) else {
                    // `\.` and a carriage return can still become the end of
                    // the rows. A longer row cannot, and is not kept.
                    if isFinal || isInsideCopyRow || count - index > 3 {
                        index = count
                        isInsideCopyRow = true
                    }
                    break scanning
                }
                var line = bytes[index..<lineEnd]
                if line.last == Byte.carriageReturn { line = line.dropLast() }
                if !isInsideCopyRow, line.elementsEqual([Byte.backslash, Byte.period]) { inCopyRows = false }
                isInsideCopyRow = false
                lineNumber += 1
                index = lineEnd + 1
                continue
            }

            if isFormat1Backup, state == .normal, byte == Byte.dash, isBeforeCode {
                guard let lineEnd = bytes[index...].firstIndex(of: Byte.newline) ?? (isFinal ? count : nil) else { break scanning }
                if Format1BackupModules.heading(bytes[index..<lineEnd])?.isModule == true {
                    try endBatch(into: &output)
                    var modules = Format1BackupModules(
                        lineNumber: lineNumber, byteOffset: pendingOffset + index, syntax: syntax
                    )
                    pendingOffset += count
                    pending.removeAll()
                    try modules.feed(Array(bytes[index...]), into: &output)
                    format1Modules = modules
                    return
                }
            }

            if syntax == .sqlserver, state == .normal, !lineHasText, byte == UInt8(ascii: "g") || byte == UInt8(ascii: "G") {
                switch Self.batchSeparator(in: bytes, at: index, isFinal: isFinal) {
                case .undecided:
                    break scanning
                case .refused where !skipsClientInput:
                    try endBatchBeforeRefusal(into: &output)
                    throw SQLStreamError.batchSeparatorLine(lineNumber: lineNumber)
                case .separator(let batchCount, let lineEnd):
                    if let batchCount, purpose != .completion {
                        try repeatBatch(batchCount, into: &output)
                    } else {
                        try endBatch(into: &output)
                    }
                    index = lineEnd
                    continue
                case .refused, .notASeparator:
                    break
                }
            }

            if atStatementStart && state == .normal {
                if Byte.isWhitespace(byte) {
                    if byte == Byte.newline {
                        lineNumber += 1
                        lineHasText = false
                    }
                    index += 1
                    continue
                }
                guard let isDelimiter = hasPrefix(delimiter, at: index) else { break scanning }
                if isDelimiter {
                    index += delimiter.count
                    lineHasText = true
                    commentOffset = nil
                    continue
                }
                if byte == Byte.semicolon {
                    index += 1
                    lineHasText = true
                    commentOffset = nil
                    continue
                }
                if isEditorText, byte >= 0x80 {
                    guard let length = Self.unicodeSpace(in: bytes, at: index, isFinal: isFinal) else { break scanning }
                    if length > 0 {
                        index += length
                        continue
                    }
                }
                if syntax == .mysql || syntax == .postgres || purpose == .client {
                    switch leadingComment(in: bytes, at: index, isFinal: isFinal) {
                    case .undecided:
                        break scanning
                    case .comment(let length, let newState):
                        inLeadingComment = true
                        if isEditorText, commentOffset == nil { commentOffset = pendingOffset + index }
                        state = newState
                        index += length
                        continue
                    case .absent:
                        break
                    }
                }
                let isSQLiteCommand = purpose == .client && syntax == .sqlite && byte == Byte.period
                // sqlite3 passes over a line that starts with `#`
                // (`process_input` in its shell.c).
                if purpose == .client, syntax == .sqlite, byte == Byte.hash {
                    inLeadingComment = true
                    state = .lineComment
                    index += 1
                    continue
                }
                if isSQLiteCommand || (syntax == .postgres && byte == Byte.backslash) {
                    guard let lineEnd = endOfLine(in: bytes, from: index, isFinal: isFinal) else {
                        break scanning
                    }
                    let name = String(decoding: bytes[(index + 1)..<lineEnd].prefix(while: { !Byte.isWhitespace($0) }), as: UTF8.self)
                    if purpose == .client || !Self.pgDumpBrackets.contains(name) {
                        guard skipsClientInput else {
                            throw SQLStreamError.psqlCommand(name, lineNumber: lineNumber)
                        }
                        output.append(SQLStreamStatement(
                            sql: String(decoding: bytes[index..<lineEnd], as: UTF8.self),
                            lineNumber: lineNumber, byteOffset: pendingOffset + index
                        ))
                    }
                    index = lineEnd
                    commentOffset = nil
                    continue
                }
                if syntax == .mysql {
                    switch try delimiterCommand(in: bytes, at: index, isFinal: isFinal) {
                    case .undecided:
                        break scanning
                    case .command(let newDelimiter, let lineEnd):
                        delimiter = newDelimiter
                        commentOffset = nil
                        index = lineEnd
                        continue
                    case .notACommand:
                        break
                    }
                }
                atStatementStart = false
                statementLine = lineNumber
                statementOffset = pendingOffset + index
            }

            switch state {
            case .normal:
                if isEditorText, byte >= 0x80 {
                    guard let length = Self.unicodeSpace(in: bytes, at: index, isFinal: isFinal) else { break scanning }
                    if length > 0 {
                        endWords()
                        if syntax == .sqlite { sqliteStatement.read(.whitespace) }
                        if syntax == .postgres { postgresWords.endWord() }
                        statement.append(contentsOf: bytes[index..<(index + length)])
                        index += length
                        continue
                    }
                }
                if byte == Byte.backslash, purpose == .client, syntax != .sqlite {
                    guard let lineEnd = endOfLine(in: bytes, from: index, isFinal: isFinal) else {
                        break scanning
                    }
                    if syntax == .mysql, index + 1 < lineEnd, bytes[index + 1] | 0x20 == UInt8(ascii: "g") {
                        var end = SQLStreamStatement(
                            sql: String(decoding: bytes[index...(index + 1)], as: UTF8.self),
                            lineNumber: lineNumber, byteOffset: pendingOffset + index
                        )
                        end.delimiter = String(decoding: delimiter, as: UTF8.self)
                        output.append(end)
                        index += 2
                        try flush(into: &output)
                        continue
                    }
                    guard index + 1 < lineEnd, isWrittenWithBackslash(bytes[index + 1]) else {
                        output.append(SQLStreamStatement(
                            sql: String(decoding: bytes[index..<lineEnd], as: UTF8.self),
                            lineNumber: lineNumber, byteOffset: pendingOffset + index
                        ))
                        index = lineEnd
                        continue
                    }
                    append(byte)
                    append(bytes[index + 1])
                    index += 2
                    continue
                }
                if purpose == .editor, syntax == .mysql, !lineHasText, byte | 0x20 == UInt8(ascii: "d") {
                    guard let isCommand = isDelimiterLine(in: bytes, at: index, isFinal: isFinal) else { break scanning }
                    if isCommand { throw SQLStreamError.delimiterInsideStatement(lineNumber: lineNumber) }
                }
                let hasOtherDelimiter = syntax == .mysql && delimiter != [Byte.semicolon]
                if hasOtherDelimiter {
                    guard let isDelimiter = hasPrefix(delimiter, at: index) else { break scanning }
                    if isDelimiter {
                        index += delimiter.count
                        hasReadOtherDelimiter = true
                        try flush(into: &output)
                        continue
                    }
                }
                if byte == Byte.semicolon, !hasOtherDelimiter || purpose == .completion {
                    index += 1
                    if syntax == .sqlserver {
                        append(byte)
                        try endStatementInBatch(into: &output)
                        continue
                    }
                    if syntax == .sqlite {
                        sqliteStatement.read(.semicolon)
                        if !sqliteStatement.isComplete, purpose != .completion {
                            statement.append(byte)
                            continue
                        }
                    }
                    if syntax == .postgres {
                        postgresWords.endWord()
                        let isInside = postgresWords.isInsideRoutineBody || postgresWords.isInsideParentheses
                        if isInside, purpose != .completion {
                            routine.endWord()
                            statement.append(byte)
                            continue
                        }
                    }
                    if !skipsClientInput {
                        routine.endWord()
                        guard !isBodyCutHere else { throw SQLStreamError.unmarkedBody(lineNumber: statementLine) }
                    }
                    try flush(into: &output)
                    continue
                }
                switch byte {
                case Byte.singleQuote:
                    endWords()
                    state = .singleQuote
                    quoteTakesEscapes = singleQuoteTakesEscapes()
                case Byte.doubleQuote:
                    endWords(beforeName: true)
                    state = .doubleQuote
                    quoteTakesEscapes = syntax == .mysql && !sqlMode.noBackslashEscapes
                case Byte.backtick where syntax != .sqlserver:
                    endWords(beforeName: true)
                    state = .backtick
                case Byte.openBracket where syntax == .sqlite || syntax == .sqlserver:
                    endWords(beforeName: true)
                    state = .bracket
                case Byte.hash, Byte.dash, Byte.slash:
                    let length: Int
                    switch Self.commentOpening(in: bytes, at: index, syntax: syntax, isFinal: isFinal) {
                    case .undecided:
                        break scanning
                    case .none:
                        length = 0
                    case .line(let opener):
                        state = .lineComment
                        length = opener
                    case .block:
                        state = .blockComment
                        length = 2
                    }
                    guard length > 0 else { break }
                    endWords()
                    batch.beginPiece(at: statement.count, byteOffset: pendingOffset + index)
                    lineHasText = true
                    if syntax == .sqlite { sqliteStatement.read(.whitespace) }
                    if syntax == .postgres { postgresWords.endWord() }
                    statement.append(contentsOf: bytes[index..<(index + length)])
                    index += length
                    continue
                // `$` after a name continues it (`ident_cont` in psqlscan.l
                // of PostgreSQL 18), so only a `$` that starts a token can
                // open a dollar quote.
                case Byte.dollar where (syntax == .standard || syntax == .postgres)
                    && !(statement.last.map { Byte.isTagCharacter($0) || $0 == Byte.dollar } ?? false):
                    var end = index + 1
                    while end < count && Byte.isTagCharacter(bytes[end]) { end += 1 }
                    if end == count && !isFinal { break scanning }
                    if end < count && bytes[end] == Byte.dollar {
                        let tag = Array(bytes[index...end])
                        endWords()
                        if syntax == .postgres { postgresWords.endWord() }
                        statement.append(contentsOf: tag)
                        state = .dollarQuote(tag: tag, bodyStart: statement.count)
                        index = end + 1
                        continue
                    }
                default:
                    break
                }
                if syntax == .sqlite { sqliteStatement.read(byte) }
                if syntax == .postgres { postgresWords.read(byte) }
                if syntax == .sqlserver {
                    batch.words.read(byte)
                    if !Byte.isWhitespace(byte) {
                        batch.beginPiece(at: statement.count, byteOffset: pendingOffset + index)
                        batch.readCode(line: lineNumber)
                    }
                } else {
                    routine.read(byte)
                }
                append(byte)
                index += 1

            case .singleQuote, .doubleQuote:
                let quote = state == .singleQuote ? Byte.singleQuote : Byte.doubleQuote
                if quoteTakesEscapes && byte == Byte.backslash {
                    guard index + 1 < count else {
                        if isFinal {
                            append(byte)
                            index += 1
                            continue
                        }
                        break scanning
                    }
                    append(byte)
                    append(bytes[index + 1])
                    index += 2
                    continue
                }
                append(byte)
                index += 1
                if byte == quote { state = .normal }

            case .backtick:
                append(byte)
                index += 1
                if byte == Byte.backtick { state = .normal }

            case .bracket:
                if syntax == .sqlserver && byte == Byte.closeBracket {
                    guard index + 1 < count || isFinal else { break scanning }
                    if index + 1 < count && bytes[index + 1] == Byte.closeBracket {
                        statement.append(contentsOf: [byte, byte])
                        index += 2
                        continue
                    }
                }
                append(byte)
                index += 1
                if byte == Byte.closeBracket { state = .normal }

            case .lineComment:
                if !inLeadingComment { append(byte) } else if byte == Byte.newline { lineNumber += 1 }
                index += 1
                if byte == Byte.newline { endComment() }

            case .blockComment:
                if byte == Byte.star {
                    guard index + 1 < count else {
                        if isFinal {
                            if !inLeadingComment { append(byte) }
                            index += 1
                            continue
                        }
                        break scanning
                    }
                    if bytes[index + 1] == Byte.slash {
                        if !inLeadingComment { statement.append(contentsOf: [Byte.star, Byte.slash]) }
                        lineHasText = true
                        index += 2
                        if commentDepth > 0 { commentDepth -= 1 } else { endComment() }
                        continue
                    }
                } else if byte == Byte.slash && (syntax == .postgres || syntax == .sqlserver) {
                    guard index + 1 < count || isFinal else { break scanning }
                    if index + 1 < count && bytes[index + 1] == Byte.star {
                        if !inLeadingComment { statement.append(contentsOf: [Byte.slash, Byte.star]) }
                        index += 2
                        commentDepth += 1
                        continue
                    }
                }
                if !inLeadingComment { append(byte) } else if byte == Byte.newline { lineNumber += 1 }
                index += 1

            case .dollarQuote(let tag, let bodyStart):
                append(byte)
                index += 1
                if byte == Byte.dollar && statement.count - tag.count >= bodyStart && statement.suffix(tag.count).elementsEqual(tag) {
                    state = .normal
                }
            }
        }

        pendingOffset += index
        pending.removeFirst(index)
    }

    /// Where the line that `index` is in ends, nil when that part of the file
    /// has not arrived yet.
    private mutating func endOfLine(in bytes: [UInt8], from index: Int, isFinal: Bool) -> Int? {
        let start = min(bytes.count, max(index, lineSearchedTo - pendingOffset))
        if let end = bytes[start...].firstIndex(of: Byte.newline) { return end }
        lineSearchedTo = pendingOffset + bytes.count
        return isFinal ? bytes.count : nil
    }

    /// Whether a backslash escapes in the single-quoted string whose opening
    /// quote is being read, which in PostgreSQL syntax depends on an `E`
    /// prefix already in `statement`.
    private func singleQuoteTakesEscapes() -> Bool {
        switch syntax {
        case .standard:
            return standardStringsTakeEscapes
        case .mysql:
            return !sqlMode.noBackslashEscapes
        case .sqlite, .sqlserver:
            return false
        case .postgres:
            guard standardConformingStrings else { return true }
            let count = statement.count
            guard count >= 1, statement[count - 1] | 0x20 == UInt8(ascii: "e") else { return false }
            return count == 1 || !Byte.isTagCharacter(statement[count - 2])
        }
    }

    /// Whether a backslash outside strings and `byte` after it are part of
    /// the SQL. In psql `\;` and `\:` stand for the character itself
    /// (https://www.postgresql.org/docs/current/app-psql.html), and `\N`
    /// is NULL to MariaDB (verified with 11.8.10). `\-` stands in the first
    /// line of a mariadb-dump file, and only takes commands away from the
    /// client (https://mariadb.com/kb/en/mariadb-command-line-client/).
    private func isWrittenWithBackslash(_ byte: UInt8) -> Bool {
        syntax == .mysql
            ? byte == UInt8(ascii: "N") || byte == Byte.dash
            : byte == Byte.semicolon || byte == UInt8(ascii: ":")
    }

    @inline(__always)
    private mutating func append(_ byte: UInt8) {
        if byte == Byte.newline {
            lineNumber += 1
            lineHasText = false
        } else if !lineHasText, syntax == .sqlserver || syntax == .mysql, !Byte.isWhitespace(byte) {
            lineHasText = true
        }
        statement.append(byte)
    }

    /// Nothing but comments has been read of the statement. Only SQL Server
    /// syntax keeps them here, as part of the definition that follows.
    private var isBeforeCode: Bool {
        atStatementStart || (syntax == .sqlserver && !batch.hasCode)
    }

    /// Ends the word being read before a quote or a comment, whose bytes the
    /// word readers do not see. `beforeName` is for a quote that can open a
    /// name.
    private mutating func endWords(beforeName: Bool = false) {
        if syntax != .sqlserver {
            routine.endWord()
        } else if beforeName {
            batch.words.readQuoted()
        } else {
            batch.words.endWord()
        }
    }

    /// Whether the `;` just read cuts a body whose end the script does not
    /// mark.
    private var isBodyCutHere: Bool {
        switch syntax {
        case .postgres: routine.isForeignToPostgres
        // `sqliteStatement` has found the end of a trigger; SQLite has no
        // other body.
        case .sqlite: !sqliteStatement.endedTrigger && routine.isInsideBody
        case .mysql, .standard: routine.isInsideBody
        case .sqlserver: false
        }
    }

    private enum BatchSeparator {
        case notASeparator
        case undecided
        /// `GO` with something after it that no client takes there.
        case refused
        /// `count` as written, unless it is 1.
        case separator(count: String?, lineEnd: Int)
    }

    /// `GO [count]` on a line of its own, in any case, which a comment can
    /// follow. It never reaches the server.
    private static func batchSeparator(in bytes: [UInt8], at index: Int, isFinal: Bool) -> BatchSeparator {
        guard index + 1 < bytes.count else { return isFinal ? .notASeparator : .undecided }
        guard bytes[index + 1] | 0x20 == UInt8(ascii: "o") else { return .notASeparator }
        guard index + 2 < bytes.count else { return isFinal ? .separator(count: nil, lineEnd: bytes.count) : .undecided }
        let follower = bytes[index + 2]
        guard Byte.isWhitespace(follower) || [Byte.dash, Byte.slash, Byte.semicolon].contains(follower) else { return .notASeparator }
        guard let lineEnd = bytes[index...].firstIndex(of: Byte.newline) ?? (isFinal ? bytes.count : nil) else { return .undecided }
        var rest = bytes[(index + 2)..<lineEnd].drop(while: Byte.isWhitespace)
        let digits = rest.prefix(while: { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) })
        rest = rest.dropFirst(digits.count).drop(while: Byte.isWhitespace)
        var hasComment = false
        while rest.starts(with: [Byte.slash, Byte.star]) {
            hasComment = true
            var end = rest.startIndex + 2
            while end + 1 < lineEnd, bytes[end] != Byte.star || bytes[end + 1] != Byte.slash { end += 1 }
            // It goes on to the next line.
            guard end + 1 < lineEnd else { return .refused }
            rest = bytes[(end + 2)..<lineEnd].drop(while: Byte.isWhitespace)
        }
        guard rest.isEmpty || rest.starts(with: [Byte.dash, Byte.dash]) else {
            if hasComment { return .refused }
            return rest.first == Byte.semicolon ? .refused : .notASeparator
        }
        let count = String(decoding: digits, as: UTF8.self)
        let runsOnce = count.isEmpty || Int(count) == 1
        return .separator(count: runsOnce ? nil : count, lineEnd: lineEnd)
    }

    /// Call after the `;` has been added to `statement`.
    private mutating func endStatementInBatch(into output: inout [SQLStreamStatement]) throws {
        batch.endPiece(at: statement.count, hasTerminator: true)
        switch purpose {
        case .editor: return
        case .completion: break
        case .file, .count, .client:
            guard batch.words.isIndependent, batch.isStreamed || statement.count > TransactSQLBatch.heldBytes else { return }
        }
        try handOutPieces(into: &output)
        batch.isStreamed = true
        statement.removeAll(keepingCapacity: true)
        atStatementStart = true
    }

    /// Hands the statements of the batch out `count` times, one round after
    /// the other, or once where nothing runs them.
    private mutating func repeatBatch(_ count: String, into output: inout [SQLStreamStatement]) throws {
        guard let times = Int(count), (1...TransactSQLBatch.mostRepeats).contains(times), !batch.isStreamed else {
            if purpose == .count { return try endBatch(into: &output) }
            try endBatchBeforeRefusal(into: &output)
            throw SQLStreamError.batchCount(count, lineNumber: lineNumber)
        }
        let first = output.count
        try endBatch(into: &output)
        guard (output.count - first) * times <= TransactSQLBatch.mostStatements else {
            if purpose == .count { return }
            // As in `endBatchBeforeRefusal`.
            if !isEditorText { output.removeSubrange(first...) }
            throw SQLStreamError.batchCount(count, lineNumber: lineNumber)
        }
        for index in output.indices[first...] { output[index].repeats = times }
        guard listsRounds else { return }
        let round = output[first...]
        for _ in 1..<times { output += round }
    }

    /// The batch before a `GO` that is refused is whole. An editor can still
    /// take the statement at the caret from it; a file stops before it.
    private mutating func endBatchBeforeRefusal(into output: inout [SQLStreamStatement]) throws {
        if isEditorText { try endBatch(into: &output) }
    }

    private mutating func endBatch(into output: inout [SQLStreamStatement]) throws {
        guard syntax == .sqlserver else { return }
        defer {
            statement.removeAll(keepingCapacity: true)
            batch = TransactSQLBatch(links: links)
            atStatementStart = true
        }
        batch.words.endWord()
        batch.endPiece(at: statement.count, hasTerminator: false)
        guard let first = batch.pieces.first else { return }
        if purpose == .editor { return try handOutLinkedPieces(into: &output) }
        if purpose == .completion || batch.words.isIndependent { return try handOutPieces(into: &output) }
        if batch.isStreamed, batch.words.definesModule || batch.words.readsWhatCameBefore {
            throw SQLStreamError.batchTooLong(lineNumber: first.line)
        }
        var end = statement.count
        while end > 0 && Byte.isWhitespace(statement[end - 1]) { end -= 1 }
        output.append(SQLStreamStatement(
            sql: try batchText(statement[..<end], at: statementOffset), lineNumber: first.line, byteOffset: statementOffset
        ))
    }

    private mutating func handOutPieces(into output: inout [SQLStreamStatement]) throws {
        defer { batch.pieces.removeAll(keepingCapacity: true) }
        for piece in batch.pieces {
            var range = piece.range
            while let last = range.last, Byte.isWhitespace(statement[last]) { range.removeLast() }
            output.append(SQLStreamStatement(
                sql: try batchText(statement[range], at: piece.byteOffset), lineNumber: piece.line, byteOffset: piece.byteOffset
            ))
        }
    }

    private func handOutLinkedPieces(into output: inout [SQLStreamStatement]) throws {
        for group in batch.linkedPieces {
            let first = batch.pieces[group.lowerBound]
            // A `;` inside the text of a routine is kept, so its last one is.
            let end = group.count == 1 ? first.range.upperBound : batch.pieces[group.upperBound - 1].endWithTerminator
            var range = first.range.lowerBound..<end
            while let last = range.last, Byte.isWhitespace(statement[last]) { range.removeLast() }
            output.append(SQLStreamStatement(
                sql: try batchText(statement[range], at: first.byteOffset), lineNumber: first.line, byteOffset: first.byteOffset
            ))
        }
    }

    private func batchText(_ bytes: ArraySlice<UInt8>, at offset: Int) throws -> String {
        guard let text = String(validating: bytes, as: UTF8.self) else {
            throw SQLStreamError.invalidEncoding(byteOffset: offset + (MySQLBinaryLiterals.firstInvalidUTF8Index(bytes) ?? 0))
        }
        return text
    }

    private mutating func endComment() {
        state = .normal
        inLeadingComment = false
    }

    /// The length of the white space outside ASCII at `index`, such as the
    /// no-break space of a text copied from a web page; 0 for any other
    /// character, nil when more bytes decide it.
    private static func unicodeSpace(in bytes: [UInt8], at index: Int, isFinal: Bool) -> Int? {
        let length: Int
        switch bytes[index] {
        case 0xC2: length = 2
        case 0xE1...0xE3: length = 3
        default: return 0
        }
        guard index + length <= bytes.count else { return isFinal ? 0 : nil }
        let character = String(decoding: bytes[index..<(index + length)], as: UTF8.self).unicodeScalars
        guard character.count == 1, let scalar = character.first else { return 0 }
        return CharacterSet.whitespacesAndNewlines.contains(scalar) ? length : 0
    }

    private enum LeadingComment {
        case absent
        case undecided
        case comment(length: Int, state: State)
    }

    /// A comment that starts at `index` before a statement's first token.
    /// It is dropped so that a client command after it, `DELIMITER` for
    /// mysql or a backslash command for psql, is still recognized where a
    /// statement starts.
    private func leadingComment(in bytes: [UInt8], at index: Int, isFinal: Bool) -> LeadingComment {
        switch Self.commentOpening(in: bytes, at: index, syntax: syntax, isFinal: isFinal) {
        case .undecided: return .undecided
        case .none: return .absent
        case .line(let length): return .comment(length: length, state: .lineComment)
        case .block: return .comment(length: 2, state: .blockComment)
        }
    }

    enum CommentOpening: Equatable {
        case none
        case undecided
        /// A comment to the end of the line, opened by `length` bytes.
        case line(length: Int)
        case block
    }

    /// The comment that `bytes` open at `index`, if any. In MySQL syntax
    /// these are the mysql client's rules, read from `add_line` in
    /// client/mysql.cc of MySQL 8.4 and checked against the mysql 8.4.13
    /// and mariadb 11.8.10 clients:
    /// - `--` opens a comment only before whitespace or the end of the
    ///   input, so `x--1` is arithmetic
    ///   (https://dev.mysql.com/doc/refman/8.4/en/ansi-diff-comments.html);
    /// - `/*!` and `/*M!` open no comment: MySQL and MariaDB run what they
    ///   hold, and the client reads it as SQL, so a quote inside is a quote
    ///   and the delimiter ends a statement there too.
    static func commentOpening(
        in bytes: [UInt8],
        at index: Int,
        syntax: SQLStreamReader.Syntax,
        isFinal: Bool
    ) -> CommentOpening {
        let count = bytes.count
        let byte = bytes[index]
        if byte == Byte.hash { return syntax == .mysql ? .line(length: 1) : .none }
        guard byte == Byte.dash || byte == Byte.slash else { return .none }
        guard index + 1 < count else { return isFinal ? .none : .undecided }
        let follower = bytes[index + 1]
        if byte == Byte.dash {
            guard follower == Byte.dash else { return .none }
            guard syntax == .mysql else { return .line(length: 2) }
            guard index + 2 < count else { return isFinal ? .line(length: 2) : .undecided }
            return Byte.isWhitespace(bytes[index + 2]) ? .line(length: 2) : .none
        }
        guard follower == Byte.star else { return .none }
        guard syntax == .mysql else { return .block }
        guard index + 2 < count else { return isFinal ? .block : .undecided }
        let third = bytes[index + 2]
        if third == Byte.bang { return .none }
        if third == UInt8(ascii: "M") {
            guard index + 3 < count else { return isFinal ? .block : .undecided }
            if bytes[index + 3] == Byte.bang { return .none }
        }
        return .block
    }

    private enum DelimiterCommand {
        case notACommand
        case undecided
        /// The new delimiter and the index of the line's end.
        case command(delimiter: [UInt8], lineEnd: Int)
    }

    /// The mysql client command `DELIMITER <string>`, which is never sent to
    /// the server. The client reads it only where a statement starts and
    /// takes its argument from the rest of the line: a string in single,
    /// double or back quotes, or else the text up to the next space
    /// (https://dev.mysql.com/doc/refman/8.4/en/mysql-commands.html, and
    /// `get_arg` and `com_delimiter` in client/mysql.cc of MySQL 8.4). Two
    /// cases differ here on purpose. The client drops a backslash that
    /// escapes the next character of an unquoted argument before it
    /// refuses one that is left; any backslash is refused here. `get_arg`
    /// ends an unquoted argument at a space only, so a tab after it stays in
    /// the delimiter; any whitespace ends it here, which also keeps the
    /// carriage return of a CRLF line out of the delimiter.
    private func delimiterCommand(in bytes: [UInt8], at index: Int, isFinal: Bool) throws -> DelimiterCommand {
        let keyword = Self.delimiterCommand
        let available = bytes.count - index
        for (offset, byte) in bytes[index...].prefix(keyword.count).enumerated() where byte | 0x20 != keyword[offset] {
            return .notACommand
        }
        guard available > keyword.count else {
            guard isFinal else { return .undecided }
            guard available == keyword.count else { return .notACommand }
            throw SQLStreamError.delimiterWithoutString(lineNumber: lineNumber)
        }
        guard Byte.isWhitespace(bytes[index + keyword.count]) else { return .notACommand }
        guard let lineEnd = bytes[index...].firstIndex(of: Byte.newline) ?? (isFinal ? bytes.count : nil) else {
            return .undecided
        }
        let argument = bytes[(index + keyword.count)..<lineEnd].drop(while: Byte.isWhitespace)
        let token: ArraySlice<UInt8>
        if let quote = argument.first, quote == Byte.singleQuote || quote == Byte.doubleQuote || quote == Byte.backtick {
            let quoted = argument.dropFirst()
            if let close = quoted.firstIndex(of: quote) {
                token = quoted[..<close]
            } else {
                token = quoted.last == UInt8(ascii: "\r") ? quoted.dropLast() : quoted
            }
        } else {
            token = argument.prefix(while: { !Byte.isWhitespace($0) })
        }
        guard !token.isEmpty else { throw SQLStreamError.delimiterWithoutString(lineNumber: lineNumber) }
        guard !token.contains(Byte.backslash) else { throw SQLStreamError.delimiterWithBackslash(lineNumber: lineNumber) }
        return .command(delimiter: Array(token), lineEnd: lineEnd)
    }

    /// Whether the line at `index`, inside a statement, can only be meant as
    /// a `DELIMITER` command: a column can be named `delimiter`, but nothing
    /// that follows a name is made of these characters alone. Nil when more
    /// bytes decide it.
    private func isDelimiterLine(in bytes: [UInt8], at index: Int, isFinal: Bool) -> Bool? {
        guard let command = try? delimiterCommand(in: bytes, at: index, isFinal: isFinal) else { return false }
        switch command {
        case .undecided: return nil
        case .notACommand: return false
        case .command(let token, let lineEnd):
            let argument = bytes[(index + Self.delimiterCommand.count)..<lineEnd].filter { !Byte.isWhitespace($0) }
            return argument == token && token.allSatisfy { Array(";/$|&!~^%@#:".utf8).contains($0) }
        }
    }

    private mutating func flush(into output: inout [SQLStreamStatement]) throws {
        defer {
            statement.removeAll(keepingCapacity: true)
            sqliteStatement = SQLiteStatementEnd()
            postgresWords = PostgresStatementWords()
            routine = RoutineBodyWords()
            atStatementStart = true
            state = .normal
            commentDepth = 0
            inLeadingComment = false
            commentOffset = nil
        }
        guard !atStatementStart else { return }
        var end = statement.count
        while end > 0 && Byte.isWhitespace(statement[end - 1]) { end -= 1 }
        guard end > 0 else { return }
        let bytes = statement[..<end]
        let sql: String
        let text: String? = purpose == .client
            ? String(decoding: bytes, as: UTF8.self) : String(validating: bytes, as: UTF8.self)
        if let decoded = text {
            sql = decoded
            // Looking for a setting in every statement took most of the time
            // of a script of short ones.
            if syntax == .mysql, Self.mayBeMySQLSet(bytes) {
                if let charset = Self.namesCharset(of: sql) {
                    namesAreUTF8 = charset.hasPrefix("utf8")
                }
                sqlMode.read(sql)
            }
            if syntax == .postgres {
                if let conforming = Self.standardConformingStringsSetting(of: sql) {
                    standardConformingStrings = conforming
                }
                postgresWords.endWord()
                if postgresWords.isCopyFromStandardInput {
                    guard skipsClientInput else {
                        throw SQLStreamError.copyFromStandardInput(lineNumber: statementLine)
                    }
                    inCopyRows = true
                }
            }
        } else if syntax == .mysql && namesAreUTF8 {
            do {
                sql = try MySQLBinaryLiterals.hexEncodingInvalidLiterals(
                    Array(bytes),
                    backslashEscapes: !sqlMode.noBackslashEscapes
                )
            } catch SQLStreamError.invalidEncoding(let byteOffset) {
                throw SQLStreamError.invalidEncoding(byteOffset: statementOffset + byteOffset)
            }
        } else {
            throw SQLStreamError.invalidEncoding(byteOffset: statementOffset + (MySQLBinaryLiterals.firstInvalidUTF8Index(bytes) ?? 0))
        }
        var read = SQLStreamStatement(sql: sql, lineNumber: statementLine, byteOffset: statementOffset)
        read.commentOffset = commentOffset
        output.append(read)
    }

    /// Whether a statement starts with `SET` or an executable comment, which
    /// is where `namesCharset` and `MySQLSQLMode` find a setting.
    private static func mayBeMySQLSet(_ statement: ArraySlice<UInt8>) -> Bool {
        if statement.starts(with: "/*!".utf8) { return true }
        let lowercased = statement.prefix(3).map { $0 | 0x20 }
        return lowercased == Array("set".utf8)
    }

    /// The value a `SET standard_conforming_strings` statement chooses, in
    /// any of the forms `SET [SESSION | LOCAL] name { TO | = } value` takes
    /// (https://www.postgresql.org/docs/current/sql-set.html); `DEFAULT`
    /// is on, the server default since PostgreSQL 9.1.
    static func standardConformingStringsSetting(of sql: String) -> Bool? {
        guard sql.utf8.count >= 3, sql.prefix(3).lowercased() == "set" else { return nil }
        var words = sql.prefix(120).lowercased()
            .split(whereSeparator: { $0.isWhitespace || $0 == "=" || $0 == "'" })
            .dropFirst()
        if let scope = words.first, scope == "session" || scope == "local" { words = words.dropFirst() }
        guard words.first == "standard_conforming_strings" else { return nil }
        words = words.dropFirst()
        if words.first == "to" { words = words.dropFirst() }
        switch words.first {
        case "on", "true", "yes", "1", "default": return true
        case "off", "false", "no", "0": return false
        default: return nil
        }
    }

    /// The character set a `SET NAMES` statement chooses, lowercased, as
    /// mysqldump writes it (`/*!50503 SET NAMES utf8mb4 */`) or by hand.
    static func namesCharset(of sql: String) -> String? {
        // Only the first words matter, and every statement passes through
        // here, including multi-megabyte INSERTs.
        var text = sql.prefix(80)
        if text.hasPrefix("/*!") {
            text = text.dropFirst(3).drop(while: \.isNumber)
        }
        let words = text.split(whereSeparator: { $0.isWhitespace }).prefix(3)
        guard words.count == 3,
              words[words.startIndex].lowercased() == "set",
              words[words.startIndex + 1].lowercased() == "names" else { return nil }
        let charset = words[words.startIndex + 2]
            .prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "'" || $0 == "\"" })
            .filter { $0 != "'" && $0 != "\"" }
        return charset.isEmpty ? nil : charset.lowercased()
    }
}

/// Whether the session's sql_mode holds NO_BACKSLASH_ESCAPES, followed
/// through the `SET` statements of a script. The mysql client asks the
/// server instead, through the SERVER_STATUS_NO_BACKSLASH_ESCAPES flag it
/// checks in `add_line` of client/mysql.cc, and stops treating a backslash
/// in a string as an escape; the server does the same
/// (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html#sqlmode_no_backslash_escapes).
/// mysqldump 8.4.13 writes each routine and trigger between
/// `SET @saved_sql_mode = @@sql_mode`, `SET sql_mode = '<its mode>'` and
/// `SET sql_mode = @saved_sql_mode`, and the dump header saves the mode in
/// `@OLD_SQL_MODE`, so a literal mode and a copy through a user variable
/// are what need following. A value this cannot work out, such as an
/// expression, leaves the mode as it was. The server's own default is
/// taken to be without NO_BACKSLASH_ESCAPES, as it is in MySQL 8.4 and
/// MariaDB 11.8.
struct MySQLSQLMode {
    private(set) var noBackslashEscapes: Bool
    /// User variables, lowercased as MySQL compares them, that hold a copy
    /// of the mode, and whether that copy has NO_BACKSLASH_ESCAPES.
    private var savedModes: [String: Bool] = [:]

    init(noBackslashEscapes: Bool = false) {
        self.noBackslashEscapes = noBackslashEscapes
    }

    mutating func read(_ sql: String) {
        // Every statement passes through here, including multi-megabyte
        // INSERTs; a SET statement is short and starts with its keyword.
        guard sql.utf8.count < 4096 else { return }
        var head = Substring(sql.prefix(32))
        if head.hasPrefix("/*!") { head = head.dropFirst(3).drop(while: \.isNumber) }
        head = head.drop(while: \.isWhitespace)
        guard head.prefix(3).lowercased() == "set", head.dropFirst(3).first?.isWhitespace == true else { return }
        var tokens = Self.tokens(of: sql)[...]
        guard tokens.first?.lowercased() == "set" else { return }
        tokens = tokens.dropFirst()
        while !tokens.isEmpty {
            let assignment = tokens.prefix(while: { $0 != "," })
            tokens = tokens.dropFirst(assignment.count + 1)
            apply(Array(assignment))
        }
    }

    private mutating func apply(_ assignment: [String]) {
        guard let equals = assignment.firstIndex(where: { $0 == "=" || $0 == ":=" }),
              equals + 2 == assignment.count else { return }
        let target = assignment[..<equals].map { $0.lowercased() }
        let value = value(of: assignment[equals + 1])
        if target == ["sql_mode"] || target == ["session", "sql_mode"] || target == ["local", "sql_mode"]
            || target == ["@@sql_mode"] || target == ["@@session.sql_mode"] || target == ["@@local.sql_mode"] {
            if let value { noBackslashEscapes = value }
        } else if target.count == 1, let name = target.first, name.hasPrefix("@"), !name.hasPrefix("@@") {
            savedModes[name] = value
        }
    }

    /// Whether `token`, assigned to sql_mode, holds NO_BACKSLASH_ESCAPES;
    /// nil when that cannot be told from the script.
    private func value(of token: String) -> Bool? {
        if token.hasPrefix("'") || token.hasPrefix("\"") {
            return token.uppercased().contains("NO_BACKSLASH_ESCAPES")
        }
        switch token.lowercased() {
        case "@@sql_mode", "@@session.sql_mode", "@@local.sql_mode":
            return noBackslashEscapes
        case "default":
            return false
        case let name where name.hasPrefix("@") && !name.hasPrefix("@@"):
            return savedModes[name]
        default:
            return nil
        }
    }

    /// Words, quoted strings with their quotes, `=`, `:=` and other
    /// punctuation of `sql`, without the `/*!NNNNN` and `*/` of an
    /// executable comment around it, and without comments, so that
    /// `SET /* note */ sql_mode = …` still names its setting.
    private static func tokens(of sql: String) -> [String] {
        var tokens: [String] = []
        var characters = Substring(sql)
        if characters.hasPrefix("/*!") {
            characters = characters.dropFirst(3).drop(while: \.isNumber)
        }
        while let first = characters.first {
            if first.isWhitespace {
                characters = characters.dropFirst()
            } else if characters.hasPrefix("/*") && !characters.hasPrefix("/*!") {
                let rest = characters.dropFirst(2)
                characters = rest.range(of: "*/").map { rest[$0.upperBound...] } ?? ""
            } else if first == "#" || (characters.hasPrefix("--") && characters.dropFirst(2).first?.isWhitespace != false) {
                characters = characters.drop(while: { !$0.isNewline })
            } else if characters.hasPrefix("*/") {
                characters = characters.dropFirst(2)
            } else if characters.hasPrefix(":=") {
                tokens.append(":=")
                characters = characters.dropFirst(2)
            } else if first == "'" || first == "\"" {
                var end = characters.index(after: characters.startIndex)
                while end < characters.endIndex && characters[end] != first { end = characters.index(after: end) }
                if end < characters.endIndex { end = characters.index(after: end) }
                tokens.append(String(characters[..<end]))
                characters = characters[end...]
            } else if first.isLetter || first.isNumber || "_@.$".contains(first) {
                let word = characters.prefix(while: { $0.isLetter || $0.isNumber || "_@.$".contains($0) })
                tokens.append(String(word))
                characters = characters.dropFirst(word.count)
            } else {
                tokens.append(String(first))
                characters = characters.dropFirst()
            }
        }
        return tokens
    }
}

/// The first words of a PostgreSQL statement, followed the way psql's
/// lexer does in `psqlscan_track_identifier` of src/fe_utils/psqlscan.l
/// (PostgreSQL 18): only unquoted identifiers outside parentheses count, and
/// once a statement starts `CREATE [OR REPLACE] FUNCTION | PROCEDURE`, BEGIN
/// counts up, END counts down and CASE counts up inside a BEGIN. psql ends
/// a statement at `;` only at depth 0, which keeps a `BEGIN ATOMIC … END`
/// body (https://www.postgresql.org/docs/current/sql-createfunction.html)
/// in its CREATE statement. The same words tell psql whether a statement
/// is `COPY … FROM STDIN` (`psqlscan_is_copy_from_stdin`), so a quoted file
/// name or a query in parentheses cannot look like one. Fed only the bytes
/// the splitter reads outside strings, comments and dollar quotes.
struct PostgresStatementWords {
    /// For each of the statement's first identifiers, the first letter of
    /// CREATE, OR, REPLACE, FUNCTION or PROCEDURE in lower case, of COPY,
    /// FROM, STDIN or STDOUT in upper case, and 0 for any other word.
    private var initials: [UInt8] = []
    private var parenDepth = 0
    private(set) var beginDepth = 0
    /// The identifier being read, lowercased and kept only up to the longest
    /// keyword; nil while reading a number.
    private var word: [UInt8]? = nil
    private var wordLength = 0
    private var inToken = false
    /// Set once the first words rule out both a routine and COPY, after
    /// which only parentheses count; it spares a long INSERT most of the
    /// per-byte work.
    private var isSettled = false

    /// psql's lexer records this many identifiers (`init_idents` in
    /// src/include/fe_utils/psqlscan_int.h).
    private static let recordedCount = 8

    var isInsideRoutineBody: Bool { beginDepth > 0 }
    /// psql ends no statement within parentheses, where CREATE RULE holds the
    /// statements it runs
    /// (https://www.postgresql.org/docs/current/sql-createrule.html).
    var isInsideParentheses: Bool { parenDepth > 0 }

    mutating func read(_ byte: UInt8) {
        if isSettled {
            if byte == UInt8(ascii: "(") {
                parenDepth += 1
            } else if byte == UInt8(ascii: ")"), parenDepth > 0 {
                parenDepth -= 1
            }
            return
        }
        if inToken && Self.continuesIdentifier(byte) {
            if word != nil, wordLength < 9 { word?.append(byte | 0x20) }
            wordLength += 1
            return
        }
        endWord()
        if Self.startsIdentifier(byte) {
            inToken = true
            word = [byte | 0x20]
            wordLength = 1
        } else if (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) {
            inToken = true
            word = nil
        } else if byte == UInt8(ascii: "(") {
            parenDepth += 1
        } else if byte == UInt8(ascii: ")") {
            if parenDepth > 0 { parenDepth -= 1 }
        }
    }

    /// Ends the identifier being read, before a byte that is not passed to
    /// `read`, such as the `;` or the opening of a comment.
    mutating func endWord() {
        guard inToken else { return }
        inToken = false
        guard let word else { return }
        self.word = nil
        guard parenDepth == 0 else { return }
        let text = wordLength == word.count ? String(decoding: word, as: UTF8.self) : ""
        if initials.count < Self.recordedCount {
            switch text {
            case "create", "or", "replace", "function", "procedure": initials.append(word[0])
            case "copy", "from", "stdin", "stdout": initials.append(word[0] & ~0x20)
            default: initials.append(0)
            }
        }
        guard isCreateRoutine else {
            isSettled = !couldBeCreateRoutine && (initial(0) != UInt8(ascii: "C") || initials.count == Self.recordedCount)
            return
        }
        switch text {
        case "begin": beginDepth += 1
        case "case": if beginDepth >= 1 { beginDepth += 1 }
        case "end": if beginDepth > 0 { beginDepth -= 1 }
        default: break
        }
    }

    private func initial(_ position: Int) -> UInt8 {
        position < initials.count ? initials[position] : 0
    }

    /// `psqlscan_is_create_routine`.
    private var isCreateRoutine: Bool {
        let f = UInt8(ascii: "f"), p = UInt8(ascii: "p")
        return initial(0) == UInt8(ascii: "c")
            && (initial(1) == f || initial(1) == p
                || (initial(1) == UInt8(ascii: "o") && initial(2) == UInt8(ascii: "r")
                    && (initial(3) == f || initial(3) == p)))
    }

    /// `psqlscan_is_copy_from_stdin`: COPY, then FROM within the recorded
    /// words, then STDIN or STDOUT right after it.
    var isCopyFromStandardInput: Bool {
        guard initial(0) == UInt8(ascii: "C") else { return false }
        guard let from = (1..<(Self.recordedCount - 1)).first(where: { initial($0) == UInt8(ascii: "F") }) else { return false }
        return initial(from + 1) == UInt8(ascii: "S")
    }

    /// Whether the words still to come could make `isCreateRoutine` true.
    private var couldBeCreateRoutine: Bool {
        let f = UInt8(ascii: "f"), p = UInt8(ascii: "p"), o = UInt8(ascii: "o")
        let count = initials.count
        guard count >= 1 else { return true }
        guard initial(0) == UInt8(ascii: "c") else { return false }
        guard count >= 2 else { return true }
        guard initial(1) == o else { return initial(1) == f || initial(1) == p }
        guard count >= 3 else { return true }
        guard initial(2) == UInt8(ascii: "r") else { return false }
        return count == 3 || initial(3) == f || initial(3) == p
    }

    /// `ident_start` of psqlscan.l: letters, `_` and every byte of a
    /// multi-byte UTF-8 sequence.
    private static func startsIdentifier(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: "_") || byte >= 0x80
            || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
    }

    /// `ident_cont` of psqlscan.l, which adds digits and `$`. A number
    /// followed by letters is one token there too (`integer_junk`).
    private static func continuesIdentifier(_ byte: UInt8) -> Bool {
        startsIdentifier(byte) || byte == UInt8(ascii: "$")
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }
}

/// Decides whether a `;` ends a SQLite statement, with the token classes
/// and state table of `sqlite3_complete` in SQLite's src/complete.c: inside
/// `CREATE [TEMP | TEMPORARY] TRIGGER` only a `;` after `; END` does, so a
/// trigger body's own statements and a `CASE … END` stay in the trigger.
/// Fed only the bytes the splitter reads outside strings, bracket
/// identifiers and comments; an opening quote or `[` counts as an ordinary
/// token, as it does there.
struct SQLiteStatementEnd {
    enum Token: Int {
        case semicolon, whitespace, other, explain, create, temp, trigger, end
    }

    /// Rows are states: 1 start, 2 normal, 3 after EXPLAIN, 4 after CREATE,
    /// 5 in a trigger, 6 after a `;` in a trigger, 7 after `; END`. State 0
    /// of the original table differs from 1 only before any token, which
    /// the splitter never feeds, so it is left out.
    private static let transitions: [[Int]] = [
        [],
        [1, 1, 2, 3, 4, 2, 2, 2],
        [1, 2, 2, 2, 2, 2, 2, 2],
        [1, 3, 3, 2, 4, 2, 2, 2],
        [1, 4, 2, 2, 2, 4, 5, 2],
        [6, 5, 5, 5, 5, 5, 5, 5],
        [6, 6, 5, 5, 5, 5, 5, 7],
        [1, 7, 5, 5, 5, 5, 5, 5],
    ]

    private var state = 1
    /// The identifier being read, kept only up to the longest keyword.
    private var word: [UInt8] = []
    private var wordLength = 0

    /// Whether the last `;` read ends the statement.
    var isComplete: Bool { state == 1 }
    /// Whether the statement that `isComplete` ended was a trigger.
    private(set) var endedTrigger = false
    /// In a trigger, and not after the END that can end it.
    var isInsideTriggerBody: Bool {
        guard state >= 5 else { return false }
        return state != 7 && !(state == 6 && isWord("end"))
    }

    mutating func read(_ token: Token) {
        finishWord()
        if state == 7, token == .semicolon { endedTrigger = true }
        state = Self.transitions[state][token.rawValue]
    }

    mutating func read(_ byte: UInt8) {
        // In states 2 and 5 every token but `;` leads back to the same
        // state, and `;` arrives through `read(_: Token)`, so the bytes of a
        // long INSERT need no word tracking. A word is never half read on
        // entering either state: the state changes only once a word ends.
        guard state != 2 && state != 5 else { return }
        if Self.isIdentifierCharacter(byte) {
            if word.count < 9 { word.append(byte | 0x20) }
            wordLength += 1
        } else if byte == 0x20 || (0x09...0x0D).contains(byte) {
            read(.whitespace)
        } else {
            read(.other)
        }
    }

    private func isWord(_ text: String) -> Bool {
        wordLength == text.utf8.count && word.elementsEqual(text.utf8)
    }

    private mutating func finishWord() {
        guard wordLength > 0 else { return }
        let token: Token
        switch wordLength == word.count ? String(decoding: word, as: UTF8.self) : "" {
        case "create": token = .create
        case "temp", "temporary": token = .temp
        case "trigger": token = .trigger
        case "end": token = .end
        case "explain": token = .explain
        default: token = .other
        }
        word.removeAll(keepingCapacity: true)
        wordLength = 0
        state = Self.transitions[state][token.rawValue]
    }

    /// `IdChar` of src/complete.c: letters, digits, `_`, `$` and every byte
    /// of a multi-byte UTF-8 sequence.
    private static func isIdentifierCharacter(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: "_") || byte == UInt8(ascii: "$") || byte >= 0x80
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
            || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
    }
}

/// mysqldump and mariadb-dump write BINARY, VARBINARY, BLOB and BIT values
/// as raw bytes inside a quoted literal unless run with `--hex-blob`, so a
/// statement need not be valid UTF-8. Observed with mysqldump 8.4.13 and
/// mariadb-dump 11.8.10: a VARBINARY value 0x00FF80C3 is written as
/// `_binary '\0` followed by the bytes FF 80 C3. A Swift string cannot carry
/// those bytes, so each such literal is rewritten as a hexadecimal literal
/// holding the same bytes, which both servers accept after the `_binary`
/// introducer too (verified with `SELECT HEX(_binary X'00FF5C')` on MySQL
/// 8.4.13 and MariaDB 11.8.10).
///
/// A hex literal takes two characters per byte, so a statement can grow to
/// twice its size in the dump and exceed the server's max_allowed_packet,
/// which the original did not: the default is 16 MiB on MariaDB 11.8.10 and
/// 64 MiB on MySQL 8.4.13. A dump made with `--hex-blob` is not rewritten.
enum MySQLBinaryLiterals {
    /// `statement` with every quoted literal that is not valid UTF-8 written
    /// as `X'…'`. Throws `invalidEncoding` with the statement-relative offset
    /// when bytes outside a literal are not valid UTF-8.
    static func hexEncodingInvalidLiterals(_ statement: [UInt8], backslashEscapes: Bool) throws -> String {
        var output: [UInt8] = []
        output.reserveCapacity(statement.count * 2)
        let count = statement.count
        var index = 0
        var runStart = 0

        func appendRun(upTo end: Int) throws {
            let run = statement[runStart..<end]
            if let invalid = firstInvalidUTF8Index(run) {
                throw SQLStreamError.invalidEncoding(byteOffset: runStart + invalid)
            }
            output.append(contentsOf: run)
        }

        while index < count {
            let byte = statement[index]
            switch byte {
            case UInt8(ascii: "'"), UInt8(ascii: "\""):
                let end = literalEnd(statement, openingAt: index, backslashEscapes: backslashEscapes)
                let content = statement[(index + 1)..<min(end, count)]
                if end < count, firstInvalidUTF8Index(content) != nil {
                    try appendRun(upTo: index)
                    output.append(contentsOf: Array("X'".utf8))
                    for value in unescaped(content, quote: byte, backslashEscapes: backslashEscapes) {
                        output.append(hexDigits[Int(value >> 4)])
                        output.append(hexDigits[Int(value & 0x0F)])
                    }
                    output.append(UInt8(ascii: "'"))
                    runStart = end + 1
                }
                index = end + 1
            case UInt8(ascii: "`"):
                index = (statement[(index + 1)...].firstIndex(of: byte) ?? count) + 1
            case UInt8(ascii: "#"), UInt8(ascii: "-"), UInt8(ascii: "/"):
                switch SQLScriptSplitter.commentOpening(in: statement, at: index, syntax: .mysql, isFinal: true) {
                case .line:
                    index = (statement[index...].firstIndex(of: UInt8(ascii: "\n")) ?? count) + 1
                case .block:
                    var end = index + 2
                    while end + 1 < count && !(statement[end] == UInt8(ascii: "*") && statement[end + 1] == UInt8(ascii: "/")) {
                        end += 1
                    }
                    index = end + 2
                case .none, .undecided:
                    index += 1
                }
            default:
                index += 1
            }
        }
        try appendRun(upTo: count)
        return String(decoding: output, as: UTF8.self)
    }

    private static let hexDigits = Array("0123456789ABCDEF".utf8)

    /// Index of the quote that closes the literal opened at `start`, or
    /// `statement.count` when it is never closed. A doubled quote and a
    /// backslash-escaped character stay inside the literal.
    private static func literalEnd(_ statement: [UInt8], openingAt start: Int, backslashEscapes: Bool) -> Int {
        let quote = statement[start]
        var index = start + 1
        while index < statement.count {
            let byte = statement[index]
            if byte == UInt8(ascii: "\\") && backslashEscapes {
                index += 2
            } else if byte == quote {
                if index + 1 < statement.count && statement[index + 1] == quote {
                    index += 2
                } else {
                    return index
                }
            } else {
                index += 1
            }
        }
        return statement.count
    }

    /// The bytes a literal's content stands for, per the escape sequences
    /// in https://dev.mysql.com/doc/refman/8.4/en/string-literals.html:
    /// `\%` and `\_` keep their backslash, and any other escaped character
    /// stands for itself.
    private static func unescaped(_ content: ArraySlice<UInt8>, quote: UInt8, backslashEscapes: Bool) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(content.count)
        var index = content.startIndex
        while index < content.endIndex {
            let byte = content[index]
            if byte == UInt8(ascii: "\\") && backslashEscapes && index + 1 < content.endIndex {
                let escaped = content[index + 1]
                switch escaped {
                case UInt8(ascii: "0"): result.append(0x00)
                case UInt8(ascii: "b"): result.append(0x08)
                case UInt8(ascii: "n"): result.append(0x0A)
                case UInt8(ascii: "r"): result.append(0x0D)
                case UInt8(ascii: "t"): result.append(0x09)
                case UInt8(ascii: "Z"): result.append(0x1A)
                case UInt8(ascii: "%"), UInt8(ascii: "_"): result.append(contentsOf: [byte, escaped])
                default: result.append(escaped)
                }
                index += 2
            } else if byte == quote && index + 1 < content.endIndex && content[index + 1] == quote {
                result.append(quote)
                index += 2
            } else {
                result.append(byte)
                index += 1
            }
        }
        return result
    }

    /// Offset, from the start of `bytes`, of the first byte that does not
    /// begin a valid UTF-8 sequence; nil when all of `bytes` is valid.
    static func firstInvalidUTF8Index(_ bytes: ArraySlice<UInt8>) -> Int? {
        var iterator = bytes.makeIterator()
        var parser = Unicode.UTF8.ForwardParser()
        var offset = 0
        while true {
            switch parser.parseScalar(from: &iterator) {
            case .valid(let scalar):
                offset += scalar.count
            case .emptyInput:
                return nil
            case .error:
                return offset
            }
        }
    }
}
