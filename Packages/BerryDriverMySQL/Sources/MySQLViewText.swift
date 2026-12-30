import BerryDriverKit

/// Finds the tables and views a view reads in the text that
/// `information_schema.VIEWS` holds.
///
/// MySQL and MariaDB do not return what the user typed there but a text they
/// write themselves: every table is named with its database, every name is in
/// backticks, except that MariaDB writes the name a `with` gives as it is, a
/// list of tables is a `join`, and there are no comments
/// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-views-table.html,
/// checked with MySQL 8.4 and 9.7 and MariaDB 11.8 and 13.1). MySQL also has
/// `VIEW_TABLE_USAGE`, which MariaDB and MySQL 5.7 lack; the server tests
/// compare the two where both exist.
enum MySQLViewText {
    /// The tables and views `text` reads, or nil when the text is empty, as
    /// for an account that may not see it, or holds something this does not
    /// recognise. Never a part of them.
    static func sources(of text: String) -> [TableRef]? {
        guard let tokens = tokens(of: text) else { return nil }
        var frames = [Frame()]
        var frame: Frame {
            get { frames[frames.count - 1] }
            set { frames[frames.count - 1] = newValue }
        }
        var sources: Set<TableRef> = []
        var commonTables: Set<String> = []
        var expected = Expected.nothing
        var hasSelect = false
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            index += 1
            switch token {
            case .symbol("("):
                frames.append(Frame(listsTables: expected == .table))
            case .symbol(")"):
                guard frames.count > 1, expected != .table else { return nil }
                frames.removeLast()
            case .symbol(","):
                if frame.listsTables { expected = .table }
                if frame.listsCommonTables { expected = .commonTable }
            case .symbol:
                guard expected != .table else { return nil }
            case let .name(first):
                var parts = [first]
                while index + 1 < tokens.count, tokens[index] == .symbol("."), case let .name(next) = tokens[index + 1] {
                    parts.append(next)
                    index += 2
                }
                switch expected {
                case .nothing: break
                case .commonTable: commonTables.insert(first.lowercased())
                case .table where parts.count == 2: sources.insert(TableRef(database: parts[0], name: parts[1]))
                case .table where parts.count == 1 && commonTables.contains(first.lowercased()): break
                case .table: return nil
                }
                expected = .nothing
            case let .word(word) where expected == .commonTable && word != "recursive":
                commonTables.insert(word)
                expected = .nothing
            case let .word(word):
                let previous = index > 1 ? tokens[index - 2] : nil
                switch word {
                case "select":
                    frame = Frame(isSelect: true)
                    hasSelect = true
                    expected = .nothing
                case "with":
                    frame.listsCommonTables = !frame.isSelect
                    expected = frame.isSelect ? .nothing : .commonTable
                case "recursive", "lateral": break
                // `extract(year from …)` and `trim(… from …)` are not in a
                // frame with a `select`, and `is distinct from` compares.
                case "from" where frame.isSelect && previous != .word("distinct"):
                    frame.listsTables = true
                    expected = .table
                case "join", "straight_join": expected = .table
                case "json_table" where expected == .table: expected = .nothing
                case "where", "group", "having", "order", "limit", "window", "union", "except", "intersect":
                    guard expected != .table else { return nil }
                    frame.listsTables = false
                default:
                    guard expected != .table else { return nil }
                }
            }
        }
        guard hasSelect, frames.count == 1, expected != .table else { return nil }
        return Array(sources)
    }

    /// The tables and views in the FROM of the outermost query, by the name
    /// they have there in lower case. A name is left out when it stands for a
    /// derived table or one of WITH, when two are the same in lower case, and
    /// when the text beside it is not recognised, so that a column is never
    /// given to a wrong table. Nil for a UNION, whose columns come from
    /// several.
    static func outermostTables(of text: String) -> [String: TableRef]? {
        guard let tokens = tokens(of: text) else { return [:] }
        /// `tables` is a list in parentheses, as a join is written.
        enum Level { case outermost, tables, other }
        var levels = [Level.outermost]
        var isListing = false, isExpected = false
        var tables: [String: TableRef] = [:]
        var others: Set<String> = []
        func note(_ name: String, _ table: TableRef?) {
            let key = name.lowercased()
            guard let table, tables[key] == nil else {
                others.insert(key)
                return
            }
            tables[key] = table
        }
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            index += 1
            let level = levels[levels.count - 1]
            let isInList = level == .tables || (level == .outermost && isListing)
            switch token {
            case .symbol("("):
                levels.append(isInList && isExpected ? .tables : .other)
            case .symbol(")"):
                guard levels.count > 1 else { return [:] }
                levels.removeLast()
                isExpected = false
                // The name of a derived table, or behind the partitions of
                // one that has a name of its own.
                if levels[levels.count - 1] != .other, index < tokens.count, case .name(let alias) = tokens[index] {
                    note(alias, nil)
                    index += 1
                }
            case .symbol(","):
                if isInList { isExpected = true }
            case .symbol: break
            case .name(let first):
                guard isInList, isExpected else { continue }
                isExpected = false
                var parts = [first]
                while index + 1 < tokens.count, tokens[index] == .symbol("."), case .name(let next) = tokens[index + 1] {
                    parts.append(next)
                    index += 2
                }
                let table = parts.count == 2 ? TableRef(database: parts[0], name: parts[1]) : nil
                guard index < tokens.count else {
                    note(parts[parts.count - 1], table)
                    continue
                }
                switch tokens[index] {
                case .name(let alias):
                    note(alias, table)
                    index += 1
                // `PARTITION (…)` and `FOR SYSTEM_TIME …` stand before the name.
                case .word("partition"), .word("for"): note(parts[parts.count - 1], nil)
                default: note(parts[parts.count - 1], table)
                }
            case .word(let word):
                switch word {
                case "select" where level == .tables, "with" where level == .tables, "values" where level == .tables:
                    levels[levels.count - 1] = .other
                    isExpected = false
                case "from" where level == .outermost && !(index > 1 && tokens[index - 2] == .word("distinct")):
                    (isListing, isExpected) = (true, true)
                case "union", "except", "intersect":
                    if level == .outermost { return nil }
                case "where", "group", "having", "order", "limit", "window", "procedure":
                    if level == .outermost { (isListing, isExpected) = (false, false) }
                case "join", "straight_join":
                    if isInList { isExpected = true }
                case "lateral": break
                default:
                    // `dual`, `json_table`, and in MariaDB a name of WITH.
                    guard isInList, isExpected else { continue }
                    isExpected = false
                    note(word, nil)
                }
            }
        }
        guard levels.count == 1 else { return [:] }
        return tables.filter { !others.contains($0.key) }
    }

    private enum Expected { case nothing, table, commonTable }

    /// What is open between two parentheses.
    private struct Frame {
        var isSelect = false
        var listsTables = false
        var listsCommonTables = false
    }

    private enum Token: Equatable {
        case name(String), word(String), symbol(Character)
    }

    /// Strings and numbers are left out: none of them is where a table can
    /// be. Nil for a quote that does not end and for a double quote, which
    /// neither server writes.
    private static func tokens(of text: String) -> [Token]? {
        var tokens: [Token] = []
        var rest = text.unicodeScalars[...]
        func isWord(_ scalar: Unicode.Scalar) -> Bool { scalar.properties.isAlphabetic || scalar.properties.numericType != nil || scalar == "_" || scalar == "$" }
        while let first = rest.popFirst() {
            switch first {
            case "`", "'":
                var quoted = String.UnicodeScalarView()
                var isClosed = false
                while let scalar = rest.popFirst() {
                    if scalar == "\\", first == "'" {
                        _ = rest.popFirst()
                    } else if scalar != first {
                        quoted.append(scalar)
                    } else if rest.first == first {
                        quoted.append(scalar)
                        rest.removeFirst()
                    } else {
                        isClosed = true
                        break
                    }
                }
                guard isClosed else { return nil }
                if first == "`" { tokens.append(.name(String(quoted))) }
            case "\"": return nil
            case _ where first.properties.isWhitespace: break
            case _ where isWord(first):
                var word = String.UnicodeScalarView([first])
                while let next = rest.first, isWord(next) {
                    word.append(next)
                    rest.removeFirst()
                }
                if first.properties.numericType == nil { tokens.append(.word(String(word).lowercased())) }
            default: tokens.append(.symbol(Character(first)))
            }
        }
        return tokens
    }
}
