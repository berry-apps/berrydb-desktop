import BerryDriverKit
import Foundation

/// The commands of an ES|QL query, read by the rules of the server's lexer
/// (https://github.com/elastic/elasticsearch/tree/main/x-pack/plugin/esql/src/main/antlr).
public struct ESQL: Sendable {
    public struct Command: Equatable, Sendable {
        /// In capitals.
        public let name: String
        /// How many parentheses it is in, as the branches of FORK are.
        public let depth: Int
        /// The words after the name. A name in quotes is one word.
        public fileprivate(set) var words: [String] = []
    }

    public private(set) var commands: [Command] = []
    /// The names before a parenthesis, in capitals: every function that is
    /// called, and words like `IN`.
    private var called: Set<String> = []
    /// False when the text ends inside of quotes or a comment, or when the
    /// server could find other commands in it. Reading stops there.
    public private(set) var isClear = true
    /// The command the text ends in, for what can come next.
    public private(set) var current: Command?

    public init(_ text: String) { read(text) }

    private mutating func read(_ text: String) {
        let bytes = Array(text.utf8)
        /// The command around each open parenthesis.
        var outer: [Int?] = []
        var current: Int?
        var expectsName = true
        /// The name that a parenthesis would call.
        var lastName: String?
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            let next = index + 1 < bytes.count ? bytes[index + 1] : 0
            if byte == Self.slash, next == Self.slash {
                index = bytes[index...].firstIndex { $0 == 10 || $0 == 13 } ?? bytes.count
                continue
            }
            if byte == Self.slash, next == Self.star {
                guard let end = Self.endOfComment(in: bytes, from: index + 2) else { return isClear = false }
                index = end
                continue
            }
            switch byte {
            case UInt8(ascii: "\""):
                guard !expectsName, let end = Self.endOfString(in: bytes, from: index) else { return isClear = false }
                if let current {
                    let quotes = CharacterSet(charactersIn: "\"")
                    commands[current].words.append(String(decoding: bytes[index..<end], as: UTF8.self).trimmingCharacters(in: quotes))
                }
                lastName = nil
                index = end
            case Self.backquote:
                guard !expectsName, let current, commands[current].quotesNames,
                      let end = Self.endOfName(in: bytes, from: index) else { return isClear = false }
                // Backquotes are allowed around the name of a function too.
                lastName = String(decoding: bytes[index + 1..<end - 1], as: UTF8.self)
                index = end
            case UInt8(ascii: "("):
                guard !expectsName else { return isClear = false }
                if let lastName { called.insert(lastName.uppercased()) }
                lastName = nil
                outer.append(current)
                if let current { expectsName = commands[current].holdsQueries }
                index += 1
            case UInt8(ascii: ")"):
                current = outer.popLast() ?? nil
                expectsName = false
                lastName = nil
                index += 1
            case UInt8(ascii: "|"), UInt8(ascii: ";"):
                expectsName = true
                lastName = nil
                index += 1
            case _ where Self.isSeparator(byte):
                if byte > UInt8(ascii: " ") { lastName = nil }
                index += 1
            default:
                let end = Self.endOfWord(in: bytes, from: index)
                if expectsName {
                    let name = bytes[index..<end].prefix { Self.isLetter($0) || $0 == UInt8(ascii: "_") }
                    guard !name.isEmpty else { return isClear = false }
                    commands.append(Command(name: String(decoding: name, as: UTF8.self).uppercased(), depth: outer.count))
                    current = commands.count - 1
                    expectsName = false
                    index += name.count
                } else {
                    if let current {
                        guard !commands[current].namesIndexes || !Self.hidesQuote(in: bytes, index..<end) else { return isClear = false }
                        commands[current].words.append(String(decoding: bytes[index..<end], as: UTF8.self))
                    }
                    lastName = String(decoding: bytes[index..<end].reversed().prefix(while: Self.isInName).reversed(), as: UTF8.self)
                    index = end
                }
            }
        }
        self.current = current.map { commands[$0] }
    }

    // MARK: What the commands say

    /// Commands that take rows and give rows. `COMPLETION` and `RERANK` are
    /// not here: they send the rows to a language model, which can cost money
    /// (https://www.elastic.co/docs/reference/query-languages/esql/commands/completion).
    /// `DENSE_VECTOR` and `DECISION` do so too
    /// (https://www.elastic.co/docs/reference/query-languages/esql/commands/decision).
    /// Neither is `INTO`, which writes the rows into an index and is part of
    /// the grammar of development builds.
    private static let readers: Set<String> = [
        "FROM", "TS", "ROW", "SHOW", "META", "SET",
        "EVAL", "WHERE", "KEEP", "LIMIT", "STATS", "SORT", "DROP", "RENAME", "DISSECT", "GROK", "ENRICH", "MV_EXPAND",
        "LOOKUP", "INLINE", "INLINESTATS", "CHANGE_POINT", "SAMPLE", "FORK", "FUSE", "MMR", "URI_PARTS",
        "REGISTERED_DOMAIN", "USER_AGENT", "IP_LOCATION", "METRICS_INFO", "TS_INFO", "TS_COLLAPSE", "FILLNULL",
        "DEDUP", "DESCRIBE", "HIGHLIGHT",
    ]
    /// Functions that send their text to a model as well
    /// (https://www.elastic.co/docs/reference/query-languages/esql/functions-operators/dense-vector-functions/text_embedding).
    private static let callsAModel: Set<String> = ["TEXT_EMBEDDING", "EMBEDDING"]
    private static let sources: Set<String> = ["FROM", "TS", "ROW", "SHOW", "META", "SET", "PROMQL"]

    /// What `query` does. Unless every command is known to only read, it is
    /// unknown, which read-only mode refuses and a protected connection asks
    /// about.
    public static func classify(_ query: String) -> ClassifiedOperation {
        let esql = ESQL(query)
        let isKnown = esql.isClear && !esql.commands.isEmpty && esql.commands.allSatisfy { readers.contains($0.name) }
        let onlyReads = isKnown && esql.called.isDisjoint(with: callsAModel)
        return ClassifiedOperation(
            effect: onlyReads ? .read : .unknown, display: query.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    /// Whether `text` is ES|QL and not the JSON of a search, which starts
    /// with a brace. A request in the form of Kibana's console,
    /// `GET /logs/_search`, is neither.
    public static func isQuery(_ text: String) -> Bool {
        guard let first = ESQL(text).commands.first?.name else { return false }
        return !["GET", "POST", "PUT", "DELETE", "HEAD"].contains(first)
    }

    /// Whether `text` starts with a command that ES|QL starts with.
    public static func startsLikeQuery(_ text: String) -> Bool {
        ESQL(text).commands.first.map { sources.contains($0.name) } ?? false
    }

    /// A query to start from. Without an index it is not one yet.
    public static func query(reading index: String) -> String { "FROM \(sourceName(index))\n| LIMIT 100" }

    /// `index` as FROM takes it: in quotes when it has a character that ends
    /// a name there. Quotes work from 8.15 on
    /// (https://www.elastic.co/docs/reference/query-languages/esql/commands/from).
    public static func sourceName(_ index: String) -> String {
        let ends = CharacterSet(charactersIn: "=|,[]()/").union(.whitespaces)
        return index.rangeOfCharacter(from: ends) == nil ? index : "\"\(index)\""
    }

    /// The names after FROM: indexes, aliases, data streams and patterns.
    public var indexNames: [String] {
        var names: [String] = []
        for command in commands where ["FROM", "TS"].contains(command.name) {
            let own = command.words.prefix { $0.uppercased() != "METADATA" }
            names += own.flatMap { $0.split(separator: ",").map(String.init) }
        }
        return names
    }

    /// The last LIMIT that is not in a branch.
    public var limit: Int? {
        commands.last { $0.name == "LIMIT" && $0.depth == 0 }?.words.first.flatMap { Int($0) }
    }

    // MARK: Lexing

    private static let slash = UInt8(ascii: "/"), star = UInt8(ascii: "*"), backquote = UInt8(ascii: "`")

    fileprivate static func isLetter(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte | 0x20)
    }

    /// Whether the name of a function can have it.
    private static func isInName(_ byte: UInt8) -> Bool {
        isLetter(byte) || byte == UInt8(ascii: "_") || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    private static func isSeparator(_ byte: UInt8) -> Bool {
        byte <= UInt8(ascii: " ") || [UInt8(ascii: ","), UInt8(ascii: "="), UInt8(ascii: "["), UInt8(ascii: "]")].contains(byte)
    }

    /// Nil for a comment that has no end, and for one with another inside:
    /// where such a comment ends depends on how the server's lexer matches.
    private static func endOfComment(in bytes: [UInt8], from start: Int) -> Int? {
        var index = start
        while index + 1 < bytes.count {
            if bytes[index] == star, bytes[index + 1] == slash { return index + 2 }
            if bytes[index] == slash, bytes[index + 1] == star { return nil }
            index += 1
        }
        return nil
    }

    /// `start` is the first quote. Three quotes hold any text, and the text
    /// can end with up to two quotes of its own.
    private static func endOfString(in bytes: [UInt8], from start: Int) -> Int? {
        let quote = UInt8(ascii: "\"")
        func isTriple(at index: Int) -> Bool { index + 2 < bytes.count && bytes[index..<index + 3].allSatisfy { $0 == quote } }
        var index = start + 1
        if isTriple(at: start) {
            index = start + 3
            while index < bytes.count, !isTriple(at: index) { index += 1 }
            guard index < bytes.count else { return nil }
            index += 3
            let most = index + 2
            while index < min(most, bytes.count), bytes[index] == quote { index += 1 }
            return index
        }
        while index < bytes.count {
            switch bytes[index] {
            case quote: return index + 1
            case 10, 13: return nil
            case UInt8(ascii: "\\"): index += 2
            default: index += 1
            }
        }
        return nil
    }

    /// Two backquotes stand for one in the name.
    private static func endOfName(in bytes: [UInt8], from start: Int) -> Int? {
        var index = start + 1
        while index < bytes.count {
            guard bytes[index] == backquote else {
                index += 1
                continue
            }
            guard index + 1 < bytes.count, bytes[index + 1] == backquote else { return index + 1 }
            index += 2
        }
        return nil
    }

    private static func endOfWord(in bytes: [UInt8], from start: Int) -> Int {
        let ends = Array("\"`|;()".utf8)
        var index = start
        while index < bytes.count, !isSeparator(bytes[index]), !ends.contains(bytes[index]) {
            let next = index + 1 < bytes.count ? bytes[index + 1] : 0
            if bytes[index] == slash, next == slash || next == star { break }
            index += 1
        }
        return index
    }

    /// In the name of an index a slash takes the character behind it along,
    /// also a quote, which then opens no text. Real names have it in dates,
    /// as in `<logs-{now/d}>`.
    private static func hidesQuote(in bytes: [UInt8], _ word: Range<Int>) -> Bool {
        word.contains { index in
            guard bytes[index] == slash else { return false }
            return index + 1 >= bytes.count || !isLetter(bytes[index + 1])
        }
    }
}

extension ESQL.Command {
    /// Whether the next word can be the name of an index or a policy.
    fileprivate var namesIndexes: Bool {
        switch name {
        case "FROM", "TS": true
        case "LOOKUP", "ENRICH": !words.contains { $0.uppercased() == "ON" }
        default: false
        }
    }

    /// Whether a backquote starts a quoted name. In the name of an index it is
    /// a letter like any other.
    fileprivate var quotesNames: Bool { !namesIndexes }

    /// Whether a parenthesis starts a query of its own.
    fileprivate var holdsQueries: Bool { ["FORK", "FROM", "TS"].contains(name) }
}
