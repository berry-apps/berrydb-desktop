/// Cuts the code of a script into words for the rules that need to know what
/// a statement is while its bytes still arrive. Fed only the bytes that
/// `SQLScriptSplitter` reads outside strings, quoted names and comments.
struct ScriptWordReader {
    /// Kept up to the longest word any rule asks for; a longer one is no
    /// keyword.
    private let longest: Int
    private var bytes: [UInt8] = []
    private var isTooLong = false

    init(longest: Int = 16) { self.longest = longest }

    /// The word that `byte` ends, in lower case; empty for one too long to
    /// be a keyword. Nil while none ended.
    mutating func read(_ byte: UInt8) -> String? {
        guard Self.isPartOfWord(byte) else { return end() }
        if bytes.count < longest {
            // Only an ASCII letter changes with this bit cleared or set.
            bytes.append((UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) ? byte | 0x20 : byte)
        } else {
            isTooLong = true
        }
        return nil
    }

    /// Ends the word being read, before a byte that is not passed to `read`.
    mutating func end() -> String? {
        guard !bytes.isEmpty else { return nil }
        defer {
            bytes.removeAll(keepingCapacity: true)
            isTooLong = false
        }
        return isTooLong ? "" : String(decoding: bytes, as: UTF8.self)
    }

    /// A byte that can come between the `.` in a name and the end of the
    /// word after it.
    fileprivate static func canStandInName(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || (0x09...0x0D).contains(byte) || isPartOfWord(byte)
    }

    /// `@` and `#` are part of a T-SQL name
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/databases/database-identifiers).
    private static func isPartOfWord(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "_"), UInt8(ascii: "$"), UInt8(ascii: "@"), UInt8(ascii: "#"), 0x80...:
            true
        default: false
        }
    }
}

/// Whether the `;` just read in a script stands inside the body of a routine,
/// trigger or event whose end the script does not mark in a way the reader
/// knows. A client that ends the statement there sends the rest of the body
/// as statements of their own, and a DELETE among them runs at once.
///
/// It says yes too often rather than too rarely: a script that is refused
/// can be marked, one that ran cannot be taken back.
struct RoutineBodyWords {
    private enum Kind {
        case undecided, function, trigger, event, block, none
    }

    private static let beforeKind: Set<String> = ["replace", "temp", "temporary", "unlogged", "foreign"]

    private var words = ScriptWordReader()
    private var kind = Kind.undecided
    private var count = 0
    private var isDefinedByCreate = false
    private var opensBlock = false
    private var caseDepth = 0
    /// Words within parentheses open nothing: there they are parameters, which
    /// PostgreSQL lets be named `begin`, or part of an expression.
    private var parenDepth = 0
    /// `REPEAT` was read last: with a `(` it is the string function of MySQL.
    private var endsInRepeat = false
    private var previous = ""
    /// A `.` came before the word being read, so it is part of a name:
    /// PostgreSQL has functions such as `app.loop`.
    private var isAfterDot = false
    private var isAtomic = false
    private var calls = false
    /// `BEGIN` was read last and opened the only block.
    private var endsInBegin = false

    @inline(__always)
    mutating func read(_ byte: UInt8) {
        if kind != .none { readCode(byte) }
    }

    private mutating func readCode(_ byte: UInt8) {
        let word = words.read(byte)
        if let word { read(word: word) }
        if byte == UInt8(ascii: ".") {
            // In `1.` it is part of the number.
            isAfterDot = word?.first?.isNumber != true
        } else if word != nil || !ScriptWordReader.canStandInName(byte) {
            // Also at the `*` of `NEW.*`, which no word follows.
            isAfterDot = false
        }
        if byte == UInt8(ascii: "(") {
            parenDepth += 1
        } else if byte == UInt8(ascii: ")"), parenDepth > 0 {
            parenDepth -= 1
        }
        if endsInRepeat, byte != UInt8(ascii: " "), !(0x09...0x0D).contains(byte) {
            if byte != UInt8(ascii: "(") { opensBlock = true }
            endsInRepeat = false
        }
    }

    mutating func endWord() {
        guard kind != .none else { return }
        if let word = words.end() { read(word: word) }
        isAfterDot = false
    }

    /// Whether the statement so far is a body cut at a `;`, for a script that
    /// marks the end of one with DELIMITER, or not at all.
    var isInsideBody: Bool {
        switch kind {
        case .undecided, .none: false
        case .function, .trigger, .event, .block: opensBlock || caseDepth > 0
        }
    }

    /// The same for a PostgreSQL script. There a trigger calls a function
    /// (https://www.postgresql.org/docs/current/sql-createtrigger.html), and
    /// a body that is not quoted starts with BEGIN ATOMIC
    /// (https://www.postgresql.org/docs/current/sql-createfunction.html), so
    /// anything else comes from another engine.
    var isForeignToPostgres: Bool {
        guard isDefinedByCreate else { return false }
        return switch kind {
        case .undecided, .none: false
        case .trigger, .event: !calls
        case .function, .block: opensBlock && !isAtomic
        }
    }

    private mutating func read(word: String) {
        // The version of an executable comment, `/*!50003` or `/*M!100000`,
        // stands before the first word.
        if let first = word.first, first.isNumber { return }
        if count == 0, word == "m" { return }
        guard parenDepth == 0, !isAfterDot else { return }
        defer { previous = word }
        count += 1
        if kind == .undecided { decide(word) }
        guard kind != .none, kind != .undecided else { return }
        let closesEmptyBlock = endsInBegin && word == "end"
        endsInBegin = word == "begin" && !opensBlock
        switch word {
        // `BEGIN END` holds nothing that could run.
        case "end" where closesEmptyBlock: opensBlock = false
        case "begin", "loop", "while": opensBlock = true
        // A FOR loop of MariaDB; the action of an event follows DO, too.
        case "do" where kind != .event: opensBlock = true
        case "repeat": endsInRepeat = true
        case "case" where previous != "end": caseDepth += 1
        case "end" where caseDepth > 0: caseDepth -= 1
        // IF … THEN; within CASE it belongs to WHEN.
        case "then" where caseDepth == 0: opensBlock = true
        case "atomic" where previous == "begin": isAtomic = true
        case "execute": calls = true
        default: break
        }
    }

    /// What the statement defines, from its words up to the kind of object.
    /// `DEFINER = user@host` can come before it, with any word in it
    /// (https://dev.mysql.com/doc/refman/8.4/en/create-trigger.html).
    private mutating func decide(_ word: String) {
        if count == 1 {
            switch word {
            case "create": isDefinedByCreate = true
            case "alter": break
            // MariaDB runs these outside a routine, too
            // (https://mariadb.com/kb/en/using-compound-statements-outside-of-stored-programs/).
            case "if", "case", "loop", "while", "repeat", "for": kind = .block
            case "begin": break
            default: kind = .none
            }
            return
        }
        if previous == "begin", count == 2 {
            kind = word == "not" ? .block : .none
            opensBlock = kind == .block
            return
        }
        switch word {
        case "function", "procedure", "package": kind = .function
        case "trigger": kind = .trigger
        case "event": kind = .event
        case "table", "view", "index", "database", "schema", "user", "role", "unique", "materialized", "extension", "sequence", "type",
             "domain", "policy", "rule":
            // Here it is the kind of object; later it can be part of an
            // account's name.
            if count == 2 || Self.beforeKind.contains(previous) { kind = .none }
        default: break
        }
    }
}
