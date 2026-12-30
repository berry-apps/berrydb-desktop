import Foundation

/// The CREATE TABLE statement of a SQLite table as `sqlite_schema` keeps it
/// (https://www.sqlite.org/schematab.html), for making the same table again
/// with single parts changed. Everything else stays as it was typed, comments
/// included.
///
/// A text that is not recognised to its last word gives nil: a part that was
/// not understood could be lost with the table it describes.
package struct SQLiteTableText: Sendable {
    package struct ForeignKey: Sendable, Hashable {
        package let name: String?
        package let columns: [String]
        package let table: String
        /// Nil when the key names none, and so means the primary key
        /// (https://www.sqlite.org/foreignkeys.html).
        package let parentColumns: [String]?
        /// What it has beyond its actions, such as DEFERRABLE.
        package let extras: String?
    }

    package struct PrimaryKey: Sendable, Hashable {
        package let name: String?
        package let columns: [String]
        /// What a key made again from its columns would lose.
        package let extras: [String]
        package let isAutoincrement: Bool
        fileprivate let isDescendingColumn: Bool

        /// Whether the index of the key has the rows in the order of its
        /// columns.
        package var isInOrder: Bool { SQLiteTableText.isInOrder(columns: columns.count, options: extras) }
    }

    /// Whether an index over so many columns has the rows in their order,
    /// forward or backward. Not when it mixes ascending and descending, nor
    /// when it names a collation, which can be another one than that of the
    /// column. `options` are what is written behind the columns, for those
    /// that have something there.
    package static func isInOrder(columns: Int, options: [String]) -> Bool {
        let words = options.map { $0.uppercased().split(separator: " ") }
        let descending = words.filter { $0.last == "DESC" }.count
        return (descending == 0 || descending == columns) && !words.contains { $0.first == "COLLATE" }
    }

    private let start: String
    /// As it is quoted in the text.
    private let name: String
    /// Up to the parenthesis that opens the list.
    private let open: String
    private var items: [Item]
    /// From the parenthesis that closes the list.
    private let end: String
    package let hasRowid: Bool
    package let isStrict: Bool
    /// An edit left a part that is not recognised.
    private var isBroken = false

    package init?(_ sql: String) {
        let tokens = CatalogToken.all(in: sql)
        let words = tokens.filter { $0.kind != .comment }
        guard words.count > 4, words[0].isWord("CREATE"), words[1].isWord("TABLE"), words[2].isName, words[3].text == "(",
              let first = tokens.firstIndex(where: { $0.source.startIndex == words[3].source.startIndex }) else { return nil }
        start = String(sql[..<words[2].source.startIndex])
        name = words[2].text
        open = String(sql[words[2].source.endIndex..<words[3].source.endIndex])

        var items: [Item] = []
        var depth = 0
        var from = words[3].source.endIndex
        var closing: Int?
        for index in tokens.indices.dropFirst(first) where closing == nil {
            let text = tokens[index].text
            if text == "(" { depth += 1 }
            if text == ")" { depth -= 1 }
            let isLast = depth == 0
            guard isLast || (depth == 1 && text == ",") else { continue }
            guard let item = Item(sql[from..<tokens[index].source.startIndex]) else { return nil }
            items.append(item)
            from = tokens[index].source.endIndex
            if isLast { closing = index }
        }
        guard let close = closing else { return nil }
        self.items = items
        end = String(sql[tokens[close].source.startIndex...])

        // https://www.sqlite.org/lang_createtable.html#tablecoldef
        let options = tokens[(close + 1)...].filter { $0.kind != .comment }.map { $0.text.uppercased() }
        var rest = options.filter { $0 != "," }
        isStrict = rest.contains("STRICT")
        rest.removeAll { $0 == "STRICT" }
        hasRowid = rest.isEmpty
        guard rest.isEmpty || rest == ["WITHOUT", "ROWID"] else { return nil }
        guard !columnNames.isEmpty, foreignKeysRead.count == foreignKeyPlaces.count, primaryKeys.count <= 1 else { return nil }
        guard items.allSatisfy(\.isPrimaryKeyRead) else { return nil }
    }

    /// Nil after an edit that left something unreadable.
    /// - Parameter other: a name to write instead of the table's own.
    package func sql(named other: String? = nil) -> String? {
        guard !isBroken else { return nil }
        return start + (other.map(Self.quoted) ?? name) + open + items.map { $0.leading + $0.text }.joined(separator: ",") + end
    }

    package static func quoted(_ name: String) -> String {
        "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    // MARK: Reading

    package var columnNames: [String] { items.compactMap { $0.column?.name } }

    /// Empty for a column that states none.
    package func typeName(of column: String) -> String? { self.column(column)?.type }

    package var primaryKey: PrimaryKey? { primaryKeys.first?.key }

    package var foreignKeys: [ForeignKey] { foreignKeysRead.map(\.key) }

    /// The column that is the number of the row, which SQLite gives to a new
    /// row by itself (https://www.sqlite.org/lang_createtable.html#rowid).
    package var numberingColumn: String? {
        guard hasRowid, let key = primaryKey, key.columns.count == 1, !key.isDescendingColumn,
              let type = typeName(of: key.columns[0]), type.uppercased() == "INTEGER" else { return nil }
        return key.columns[0]
    }

    /// A name for the number of the row that no column has taken
    /// (https://www.sqlite.org/lang_createtable.html#rowid).
    package var rowidName: String? {
        guard hasRowid else { return nil }
        let taken = Set(columnNames.map { $0.lowercased() })
        return ["rowid", "_rowid_", "oid"].first { !taken.contains($0) }
    }

    private func column(_ name: String) -> Column? { items.lazy.compactMap(\.column).first { $0.name == name } }

    private func place(of column: String) -> Int? { items.firstIndex { $0.column?.name == column } }

    /// The column as its own definition spells it. SQLite takes ASCII letters
    /// of either case for the same.
    private func resolved(_ name: String) -> String {
        columnNames.first { $0 == name } ?? columnNames.first { $0.lowercased() == name.lowercased() } ?? name
    }

    private struct Place<Key> {
        let item: Int
        /// Nil for a constraint of the table.
        let part: Int?
        let key: Key
    }

    private var primaryKeys: [Place<PrimaryKey>] {
        items.indices.flatMap { index -> [Place<PrimaryKey>] in
            let item = items[index]
            return item.parts.indices.compactMap { place in
                guard let key = item.parts[place].primaryKey(ofColumn: item.column?.name) else { return nil }
                let named = PrimaryKey(
                    name: key.name, columns: key.columns.map(resolved), extras: key.extras, isAutoincrement: key.isAutoincrement,
                    isDescendingColumn: key.isDescendingColumn
                )
                return Place(item: index, part: item.column == nil ? nil : place, key: named)
            }
        }
    }

    private var foreignKeyPlaces: [(item: Int, part: Int)] {
        items.indices.flatMap { index in
            items[index].parts.indices.filter { items[index].parts[$0].isForeignKey }.map { (item: index, part: $0) }
        }
    }

    private var foreignKeysRead: [Place<ForeignKey>] {
        foreignKeyPlaces.compactMap { place in
            let item = items[place.item]
            guard let key = item.parts[place.part].foreignKey(ofColumn: item.column?.name) else { return nil }
            let named = ForeignKey(
                name: key.name, columns: key.columns.map(resolved), table: key.table, parentColumns: key.parentColumns,
                extras: key.extras
            )
            return Place(item: place.item, part: item.column == nil ? nil : place.part, key: named)
        }
    }

    // MARK: Changing

    package mutating func setType(_ type: String, of name: String) {
        guard let place = place(of: name), let column = items[place].column else { return isBroken = true }
        if let range = column.typeRange {
            replace(range, with: type, in: place)
        } else {
            replace(column.nameEnd..<column.nameEnd, with: " " + type, in: place)
        }
    }

    package mutating func setNullable(_ isNullable: Bool, of name: String) {
        guard let place = place(of: name) else { return isBroken = true }
        let unwanted = isNullable ? "NOT" : "NULL"
        while !isBroken, let part = items[place].parts.first(where: { $0.keyword == unwanted }) { remove(part, from: place) }
        guard !isBroken, !isNullable, !items[place].parts.contains(where: { $0.keyword == "NOT" }) else { return }
        insertBehindType(" NOT NULL", in: place)
    }

    /// - Parameter value: from `defaultText(_:)`; nil for none.
    package mutating func setDefault(_ value: String?, of name: String) {
        guard let place = place(of: name) else { return isBroken = true }
        while !isBroken, let part = items[place].parts.first(where: { $0.keyword == "DEFAULT" }) { remove(part, from: place) }
        if !isBroken, let value { insertBehindType(" DEFAULT " + value, in: place) }
    }

    package mutating func removePrimaryKey() {
        guard let found = primaryKeys.first else { return }
        remove(item: found.item, part: found.part)
    }

    package mutating func addPrimaryKey(_ columns: [String], name: String?) {
        add((name.map { "CONSTRAINT \(Self.quoted($0)) " } ?? "") + "PRIMARY KEY (\(columns.map(Self.quoted).joined(separator: ", ")))")
    }

    package mutating func remove(_ key: ForeignKey) {
        let found = foreignKeysRead.filter { $0.key == key }
        guard found.count == 1 else { return isBroken = true }
        remove(item: found[0].item, part: found[0].part)
    }

    /// Adds a constraint of the table.
    package mutating func add(_ constraint: String) {
        guard let last = items.last else { return isBroken = true }
        var trailing = ""
        // The end of a line ends its comment.
        if CatalogToken.all(in: last.text).last?.source.hasPrefix("--") != true {
            let kept = last.text.prefix(last.text.count - last.text.reversed().prefix(while: \.isWhitespace).count)
            trailing = String(last.text[kept.endIndex...])
            replaceItem(items.count - 1, leading: last.leading, text: String(kept))
        }
        guard let item = Item(leading: "\n  ", text: constraint + trailing) else { return isBroken = true }
        items.append(item)
    }

    private mutating func remove(item: Int, part: Int?) {
        if let part { return remove(items[item].parts[part], from: item) }
        // A comment in front of an item is often about the one before it.
        guard item > 0 else { return isBroken = true }
        let leading = items[item].leading
        items.remove(at: item)
        replaceItem(item - 1, leading: items[item - 1].leading, text: items[item - 1].text + leading)
    }

    private mutating func remove(_ part: Part, from place: Int) {
        let text = items[place].text
        var start = part.range.lowerBound
        while start > text.startIndex, [" ", "\t"].contains(text[text.index(before: start)]) { start = text.index(before: start) }
        replace(start..<part.range.upperBound, with: "", in: place)
    }

    private mutating func insertBehindType(_ text: String, in place: Int) {
        guard let column = items[place].column else { return isBroken = true }
        let end = column.typeRange?.upperBound ?? column.nameEnd
        replace(end..<end, with: text, in: place)
    }

    private mutating func replace(_ range: Range<String.Index>, with new: String, in place: Int) {
        var text = items[place].text
        text.replaceSubrange(range, with: new)
        replaceItem(place, leading: items[place].leading, text: text)
    }

    private mutating func replaceItem(_ place: Int, leading: String, text: String) {
        guard let item = Item(leading: leading, text: text) else { return isBroken = true }
        items[place] = item
    }

    // MARK: What was typed

    /// The value as DEFAULT takes it: a literal as it is and any other
    /// expression in parentheses, which `PRAGMA table_info` leaves out
    /// (https://www.sqlite.org/lang_createtable.html#dfltval). Nil when it is
    /// not one expression.
    package static func defaultText(_ value: String) -> String? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = CatalogToken.all(in: value)
        guard isBalanced(tokens), !tokens.contains(where: { $0.kind == .comment || $0.text == ";" }) else { return nil }
        if tokens.count == 1, tokens[0].isName { return value }
        if tokens.count == 2, tokens[0].isWord("X"), tokens[1].kind == .string { return value }
        let number = value.hasPrefix("-") || value.hasPrefix("+") ? String(value.dropFirst()) : value
        if number.first?.isNumber == true || number.first == ".", Double(number) != nil { return value }
        var depth = 0
        for (place, token) in tokens.enumerated() {
            if token.text == "(" { depth += 1 }
            if token.text == ")" { depth -= 1 }
            if depth == 0, place < tokens.count - 1 { return "(\(value))" }
        }
        return value
    }

    /// Whether the text is the name of a type and nothing that follows one
    /// (https://www.sqlite.org/syntax/type-name.html).
    package static func isType(_ text: String) -> Bool {
        let tokens = CatalogToken.all(in: text)
        let words = tokens.prefix { $0.isName && !Part.starters.contains($0.text.uppercased()) }
        guard isBalanced(tokens), !words.isEmpty else { return false }
        let rest = tokens.dropFirst(words.count)
        guard let last = rest.last else { return true }
        guard rest.first?.text == "(", last.text == ")", rest.count > 2 else { return false }
        return rest.dropFirst().dropLast().allSatisfy { token in
            (token.kind == .word && token.text.allSatisfy(\.isNumber)) || [",", "+", "-", "."].contains(token.text)
        }
    }

    /// Whether every parenthesis and every quote has its other end.
    fileprivate static func isBalanced(_ tokens: [CatalogToken]) -> Bool {
        var depth = 0
        for token in tokens {
            guard token.isClosed else { return false }
            if token.text == "(" { depth += 1 }
            if token.text == ")" { depth -= 1 }
            if depth < 0 { return false }
        }
        return depth == 0 && !tokens.isEmpty
    }
}

// MARK: - One column or constraint

extension SQLiteTableText {
    fileprivate struct Column: Sendable {
        let name: String
        let nameEnd: String.Index
        let type: String
        let typeRange: Range<String.Index>?
    }

    fileprivate struct Item: Sendable {
        /// Spaces and comments in front of the first word.
        let leading: String
        /// From there to the comma or parenthesis behind it.
        let text: String
        /// Nil for a constraint of the table.
        let column: Column?
        /// The constraints of the column, or the one of the table.
        let parts: [Part]

        private static let ofTable: Set<String> = ["CONSTRAINT", "PRIMARY", "UNIQUE", "CHECK", "FOREIGN"]

        init?(_ whole: Substring) {
            guard let first = CatalogToken.all(in: String(whole)).first(where: { $0.kind != .comment }) else { return nil }
            // The place in the copy counts the same characters.
            let offset = first.source.base.distance(from: first.source.base.startIndex, to: first.source.startIndex)
            self.init(leading: String(whole.prefix(offset)), text: String(whole.dropFirst(offset)))
        }

        init?(leading: String, text: String) {
            let tokens = CatalogToken.all(in: text).filter { $0.kind != .comment }
            guard let first = tokens.first, SQLiteTableText.isBalanced(tokens) else { return nil }
            self.leading = leading
            self.text = text
            if first.kind == .word, Self.ofTable.contains(first.text.uppercased()) {
                guard let part = Part(tokens), part.keyword != "" else { return nil }
                // SQLite lets the comma between two of them be left out.
                var depth = 0
                for token in part.tokens.dropFirst() {
                    if token.text == "(" { depth += 1 }
                    if token.text == ")" { depth -= 1 }
                    if depth == 0, token.kind == .word, Self.ofTable.contains(token.text.uppercased()) { return nil }
                }
                column = nil
                parts = [part]
                return
            }
            guard first.isName else { return nil }
            let rest = tokens.dropFirst()
            let typed = rest.prefix { !Part.begins($0, behind: nil, before: nil) }
            var range: Range<String.Index>?
            if let from = typed.first, let to = typed.last { range = from.source.startIndex..<to.source.endIndex }
            column = Column(
                name: first.name, nameEnd: first.source.endIndex, type: range.map { String(text[$0]) } ?? "", typeRange: range
            )
            guard let parts = Part.all(in: Array(rest.dropFirst(typed.count))) else { return nil }
            self.parts = parts
        }

        /// False when a primary key is there whose columns were not read.
        var isPrimaryKeyRead: Bool {
            parts.allSatisfy { $0.keyword != "PRIMARY" || $0.primaryKey(ofColumn: column?.name) != nil }
        }
    }

    /// One constraint, with its name
    /// (https://www.sqlite.org/syntax/column-constraint.html,
    /// https://www.sqlite.org/syntax/table-constraint.html).
    fileprivate struct Part: Sendable {
        let name: String?
        /// The word it begins with behind the name. Empty when a name is all
        /// there is, which SQLite allows.
        let keyword: String
        /// From the keyword on, without comments.
        let tokens: [CatalogToken]
        /// In the text of its item.
        let range: Range<String.Index>

        static let starters: Set<String> = [
            "CONSTRAINT", "PRIMARY", "NOT", "NULL", "UNIQUE", "CHECK", "DEFAULT", "COLLATE", "REFERENCES", "GENERATED", "AS",
        ]

        init?(_ all: [CatalogToken]) {
            guard let first = all.first, let last = all.last else { return nil }
            var rest = all[...]
            var name: String?
            if first.isWord("CONSTRAINT") {
                guard all.count > 1, all[1].isName else { return nil }
                name = all[1].name
                rest = rest.dropFirst(2)
            }
            self.name = name
            tokens = Array(rest)
            keyword = tokens.first?.text.uppercased() ?? ""
            range = first.source.startIndex..<last.source.endIndex
        }

        /// Whether a constraint of a column begins with the token.
        static func begins(_ token: CatalogToken, behind previous: CatalogToken?, before next: CatalogToken?) -> Bool {
            guard token.kind == .word, starters.contains(token.text.uppercased()) else { return false }
            func follows(_ words: String...) -> Bool { words.contains { previous?.isWord($0) == true } }
            switch token.text.uppercased() {
            case "NULL": return !follows("NOT", "SET", "DEFAULT")
            case "DEFAULT": return !follows("SET")
            // The other one is NOT DEFERRABLE of a foreign key.
            case "NOT": return next == nil || next?.isWord("NULL") == true
            case "AS": return !follows("ALWAYS")
            default: return true
            }
        }

        static func all(in tokens: [CatalogToken]) -> [Part]? {
            var groups: [[CatalogToken]] = []
            var depth = 0
            for (place, token) in tokens.enumerated() {
                let isOutside = depth == 0
                if token.text == "(" { depth += 1 }
                if token.text == ")" { depth -= 1 }
                let previous = place > 0 ? tokens[place - 1] : nil
                let next = place + 1 < tokens.count ? tokens[place + 1] : nil
                // Behind these a word is a name, whatever it looks like.
                let isNameHere = ["CONSTRAINT", "COLLATE", "REFERENCES"].contains { previous?.isWord($0) == true }
                let isNamed = groups.last.map { $0.count == 2 && $0[0].isWord("CONSTRAINT") } ?? false
                let begins = isOutside && !isNameHere && Self.begins(token, behind: previous, before: next)
                if begins, !isNamed || token.isWord("CONSTRAINT") {
                    groups.append([token])
                } else {
                    guard !groups.isEmpty else { return nil }
                    groups[groups.count - 1].append(token)
                }
            }
            let parts = groups.compactMap(Part.init)
            return parts.count == groups.count ? parts : nil
        }

        // MARK: Keys

        var isForeignKey: Bool { keyword == "REFERENCES" || keyword == "FOREIGN" }

        func foreignKey(ofColumn column: String?) -> ForeignKey? {
            guard let start = tokens.firstIndex(where: { $0.isWord("REFERENCES") }), tokens.count > start + 1,
                  tokens[start + 1].isName else { return nil }
            let own = keyword == "FOREIGN" ? Self.elements(of: tokens[..<start])?.map(\.name) : column.map { [$0] }
            guard let columns = own else { return nil }
            var rest = tokens[(start + 2)...]
            var parents: [String]?
            if rest.first?.text == "(" {
                guard let list = Self.elements(of: rest), let close = rest.firstIndex(where: { $0.text == ")" }) else { return nil }
                parents = list.map(\.name)
                rest = tokens[(close + 1)...]
            }
            var extras: [String] = []
            while let token = rest.first {
                guard token.isWord("ON") else {
                    extras.append(token.text)
                    rest = rest.dropFirst()
                    continue
                }
                let action = rest.dropFirst(2).first
                let isLong = action?.isWord("SET") == true || action?.isWord("NO") == true
                rest = rest.dropFirst(isLong ? 4 : 3)
            }
            return ForeignKey(
                name: name, columns: columns, table: tokens[start + 1].name, parentColumns: parents,
                extras: extras.isEmpty ? nil : extras.joined(separator: " ")
            )
        }

        func primaryKey(ofColumn column: String?) -> PrimaryKey? {
            guard keyword == "PRIMARY", tokens.count > 1, tokens[1].isWord("KEY") else { return nil }
            var extras: [String] = []
            var isAutoincrement = false
            /// What follows a column or the whole key.
            func take(_ words: some Sequence<CatalogToken>) {
                let texts = words.filter { !$0.isWord("ASC") }.map(\.text)
                if texts.contains(where: { $0.uppercased() == "AUTOINCREMENT" }) { isAutoincrement = true }
                let others = texts.filter { $0.uppercased() != "AUTOINCREMENT" }
                if !others.isEmpty { extras.append(others.joined(separator: " ")) }
            }
            if let column {
                take(tokens.dropFirst(2))
                return PrimaryKey(
                    name: name, columns: [column], extras: extras, isAutoincrement: isAutoincrement,
                    isDescendingColumn: tokens.dropFirst(2).first?.isWord("DESC") == true
                )
            }
            guard let close = tokens.lastIndex(where: { $0.text == ")" }) else { return nil }
            var columns: [String] = []
            let elements = tokens[..<close].dropFirst(3).split(omittingEmptySubsequences: false) { $0.text == "," }
            for element in elements {
                guard let first = element.first, first.isName else { return nil }
                columns.append(first.name)
                take(element.dropFirst())
            }
            take(tokens[(close + 1)...])
            guard !columns.isEmpty else { return nil }
            return PrimaryKey(name: name, columns: columns, extras: extras, isAutoincrement: isAutoincrement, isDescendingColumn: false)
        }

        /// The names in the first pair of parentheses, nil when it holds
        /// anything else.
        private static func elements(of tokens: ArraySlice<CatalogToken>) -> [CatalogToken]? {
            guard let open = tokens.firstIndex(where: { $0.text == "(" }), let close = tokens.firstIndex(where: { $0.text == ")" }),
                  close > open + 1 else { return nil }
            let list = tokens[(open + 1)..<close]
            for (place, token) in list.enumerated() {
                guard place.isMultiple(of: 2) ? token.isName : token.text == "," else { return nil }
            }
            return list.count.isMultiple(of: 2) ? nil : list.filter(\.isName)
        }
    }
}

extension CatalogToken {
    /// SQLite takes a string for a name where only a name can stand
    /// (https://www.sqlite.org/lang_keywords.html).
    fileprivate var isName: Bool { kind == .word || kind == .quotedName || kind == .string }

    /// Whether a quoted text ends with its quote. A doubled one inside does
    /// not end it, so an even number of them does.
    fileprivate var isClosed: Bool {
        guard kind == .string || kind == .quotedName, let quote = source.first else { return true }
        if quote == "[" { return source.last == "]" }
        return source.filter { $0 == quote }.count.isMultiple(of: 2)
    }
}
