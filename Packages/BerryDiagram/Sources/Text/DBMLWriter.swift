import BerryDriverKit

/// Writes a diagram in DBML, the Database Markup Language.
///
/// Names are always quoted, as the official exporter writes them, so no name
/// can be taken for a word of the language. Grammar and documentation:
/// https://github.com/holistics/dbml/tree/v13.1.1/packages/dbml-parse/src/core
/// https://github.com/holistics/dbml/blob/v13.1.1/dbml-homepage/docs/docs.md
public enum DBMLWriter {
    /// - Parameters:
    ///   - detail: The columns to list. `.names` lists those of `.keys`: a table
    ///     needs a column, and a relationship is between columns.
    ///   - expanded: Tables that list every column.
    ///   - omittedTableCount: How many tables belong to the diagram and are
    ///     not in `model`.
    public static func text(
        of model: DiagramModel, detail: DiagramDetail, expanded: Set<DiagramNodeID> = [], omittedTableCount: Int = 0
    ) -> WrittenDiagram {
        let content = TextContent(
            model, detail: detail == .names ? .keys : detail, expanded: expanded, omittedTableCount: omittedTableCount
        )
        var losses = TextLosses()
        content.addLosses(to: &losses)

        var distinct = DistinctNames()
        let names = content.tables.map { table in
            let ref = table.table.ref
            // The schema that a table without one belongs to.
            let schema = ref.database ?? "public"
            let prefix = schema.spelledOut + "\u{1}"
            let name = String(distinct.distinct(prefix + ref.name.orNoName).dropFirst(prefix.count))
            if name != ref.name { losses.add(.names, table.name) }
            return [ref.database, name].compactMap { $0 }.map(quoted).joined(separator: ".")
        }

        let columns = content.tables.map(ColumnNames.init)

        var blocks = [content.omissions.map { $0 + "." }, content.remark].compactMap { $0 }.map { "// " + $0 }
        for (index, table) in content.tables.enumerated() {
            let name = names[index]
            if table.columns.isEmpty {
                losses.add(.tablesWithoutColumns, table.name)
                blocks.append("// Table \(name) is left out: it has no columns here.")
            } else {
                blocks.append(self.table(table, name: name, columns: columns[index], losses: &losses))
            }
        }
        var written: Set<Set<String>> = []
        for key in content.keys {
            let line = ref(key, names: names, columns: columns, written: &written, losses: &losses)
            if key.parent != nil, line.hasPrefix("//") { losses.add(.keysInComments, key.name) }
            blocks.append(line)
        }
        // A `Ref` is a foreign key wherever the file is read.
        for guess in content.guesses {
            guard guess.parent != nil || guess.isConfirmed else { continue }
            let child = names[guess.child] + "." + columns[guess.child].list(guess.constraint.pairs.map(\.column))
            let target = parentName(of: guess, names: names, columns: columns) + (guess.parent == nil ? ", which is not in this file" : "")
            let standing = guess.standing.prefix(1).uppercased() + guess.standing.dropFirst()
            blocks.append("// \(standing), and not declared as a foreign key: \(child) refers to \(target).")
        }
        return WrittenDiagram(text: blocks.map { $0 + "\n" }.joined(separator: "\n"), losses: losses.list)
    }

    /// The columns that the text lists for a table, by their spelled-out
    /// names. The parser takes neither an empty name nor one name twice.
    private struct ColumnNames {
        private var written: [String: String] = [:]

        init(_ table: TextContent.Table) {
            // The others keep their names, wherever the empty one is.
            var distinct = DistinctNames()
            let names = table.columns.map(\.name)
            for name in names.filter({ !$0.isEmpty }) + names.filter(\.isEmpty) {
                written[name.spelledOut] = distinct.distinct(name.orNoName)
            }
        }

        func contains(_ names: [String]) -> Bool { names.allSatisfy { written[$0.spelledOut] != nil } }

        /// `"a"`, or `("a", "b")`.
        func list(_ names: [String]) -> String {
            TextContent.list(names.map { quoted(written[$0.spelledOut] ?? $0.orNoName) })
        }
    }

    private static func table(
        _ table: TextContent.Table, name: String, columns: ColumnNames, losses: inout TextLosses
    ) -> String {
        var lines = ["Table \(name)" + list(table.note.map { ["note: " + string($0)] } ?? []) + " {"]
        let singleUnique = Set(table.uniqueKeys.filter { $0.columns.count == 1 && $0.name == nil }.map { $0.columns[0].spelledOut })
        for column in table.columns {
            var settings: [String] = []
            if column.isPrimaryKey, table.primaryKey.count == 1 { settings.append("pk") }
            if singleUnique.contains(column.name.spelledOut) { settings.append("unique") }
            // A column without either is one that may be null.
            if !column.isNullable { settings.append("not null") }
            if column.name.isEmpty { losses.add(.names, table.name + ".") }
            lines.append("  \(columns.list([column.name])) \(type(column.type))" + list(settings))
        }

        var indexes: [String] = []
        if table.primaryKey.count > 1 { indexes.append(columns.list(table.primaryKey) + " [pk]") }
        for key in table.uniqueKeys where key.columns.count > 1 || key.name != nil {
            indexes.append(columns.list(key.columns) + list(["unique"] + (key.name.map { ["name: " + string($0)] } ?? [])))
        }
        if !indexes.isEmpty { lines += ["", "  indexes {"] + indexes.map { "    " + $0 } + ["  }"] }
        return (lines + ["}"]).joined(separator: "\n")
    }

    /// With the columns that are referred to, where all of them are known.
    private static func parentName(of key: TextContent.Key, names: [String], columns: [ColumnNames]) -> String {
        let referenced = key.constraint.pairs.compactMap(\.referencedColumn)
        let target = [key.constraint.target.database, key.constraint.target.name].compactMap { $0 }.map(quoted).joined(separator: ".")
        let table = key.parent.map { names[$0] } ?? target
        guard referenced.count == key.constraint.pairs.count, !referenced.isEmpty else { return table }
        return table + "." + (key.parent.map { columns[$0].list(referenced) } ?? TextContent.list(referenced.map { quoted($0.orNoName) }))
    }

    /// The parent on the left, as the official importer writes the keys of a
    /// database. In a one-to-one relationship the column on the right is the
    /// one that has the key.
    ///
    /// A question mark next to the sign says that this side can have no row.
    /// Without one it has at least one, and no database makes a parent have
    /// children, so the right side always has it. Version 9 of the parser
    /// brought it
    /// (https://github.com/holistics/dbml/blob/v13.1.1/packages/dbml-parse/src/core/types/relation.ts).
    private static func ref(
        _ key: TextContent.Key, names: [String], columns: [ColumnNames], written: inout Set<Set<String>>,
        losses: inout TextLosses
    ) -> String {
        let constraint = key.constraint
        let childColumns = constraint.pairs.map(\.column)
        let child = names[key.child] + "." + columns[key.child].list(childColumns)
        func comment(_ kind: TextLoss.Kind, _ words: String) -> String {
            losses.add(kind, key.name)
            return "// \(child) \(words)"
        }

        guard constraint.isTargetKnown else { return "// \(child) refers to a table that is not known." }
        let referenced = constraint.pairs.compactMap(\.referencedColumn)
        let parent = parentName(of: key, names: names, columns: columns)
        guard let parentIndex = key.parent else {
            return "// \(child) refers to \(parent), which is not in this file."
        }
        // A relationship to one row is not what the key says.
        if constraint.matchesPeriod {
            return "// \(child) refers to \(parent) by period, which can be several rows."
        }

        guard !referenced.isEmpty, referenced.count == constraint.pairs.count,
              columns[key.child].contains(childColumns), columns[parentIndex].contains(referenced) else {
            return comment(.keyColumnsNotKnown, "refers to \(parent), whose columns are not all known.")
        }
        // The parser compares the two sides in either direction and the
        // columns in any order.
        func side(_ table: Int, _ columns: [String]) -> String {
            "\(table)\u{1}" + columns.map(\.spelledOut).sorted().joined(separator: "\u{1}")
        }
        let sides: Set = [side(key.child, childColumns), side(parentIndex, referenced)]
        guard sides.count == 2, written.insert(sides).inserted else {
            return comment(.repeatedKeys, sides.count == 2 ? "refers to \(parent) once more." : "refers to itself.")
        }

        let sign = (key.needsParent ? "" : "?") + (key.cardinality.child == .zeroOrOne ? "-" : "<") + "?"
        let name = constraint.name.map { $0.isEmpty ? "" : " " + quoted($0) } ?? ""
        return "Ref\(name): \(parent) \(sign) \(child)" + list(settings(of: key, losses: &losses))
    }

    private static func settings(of key: TextContent.Key, losses: inout TextLosses) -> [String] {
        let constraint = key.constraint
        var settings: [String] = []
        // What a server does without being told to is not worth a word.
        for (event, action) in [("delete", constraint.onDelete), ("update", constraint.onUpdate)] {
            if let action, action != .noAction { settings.append(event + ": " + action.rawValue.lowercased()) }
        }
        var notes: [String] = []
        // `inactive` draws the line dotted. It is in the grammar and not in
        // the documentation (https://github.com/holistics/dbml/pull/901).
        if constraint.isEnforced == false {
            settings.append("inactive")
            notes.append("Not enforced.")
        } else if key.hasUncheckedRows {
            notes.append("Existing rows not checked.")
        }
        if let columns = constraint.onDeleteColumns, constraint.onDelete != nil {
            losses.add(.actionColumns, key.name)
            notes.append("ON DELETE sets only \(columns.joined(separator: ", ")).")
        }
        if !notes.isEmpty { settings.append("note: " + string(notes.joined(separator: " "))) }
        return settings
    }

    private static func list(_ settings: [String]) -> String {
        settings.isEmpty ? "" : " [" + settings.joined(separator: ", ") + "]"
    }

    /// The type as it is where it is one word with numbers behind it, as in
    /// `numeric(10,2)`, and quoted otherwise.
    static func type(_ type: String) -> String {
        let scalars = type.unicodeScalars
        let digits: ClosedRange<Unicode.Scalar> = "0"..."9"
        let word = scalars.prefix { $0.isASCIILetterOrDigit || $0 == "_" }
        guard let first = word.first, !digits.contains(first) else { return quoted(type) }
        let rest = scalars[word.endIndex...]
        if rest.isEmpty { return type }
        guard rest.first == "(", rest.last == ")", rest.count > 2 else { return quoted(type) }
        let numbers = rest.dropFirst().dropLast().split(separator: ",", omittingEmptySubsequences: false)
        let areNumbers = numbers.allSatisfy { number in !number.isEmpty && number.allSatisfy(digits.contains) }
        return areNumbers ? type : quoted(type)
    }

    static func quoted(_ name: String) -> String { literal(name, quote: "\"") }

    static func string(_ text: String) -> String { literal(text, quote: "'") }

    /// Both kinds of quotes take the same escapes
    /// (https://github.com/holistics/dbml/blob/v13.1.1/packages/dbml-parse/src/core/lexer/lexer.ts,
    /// `escapedString`), so every name can be written exactly. Characters
    /// that cannot be seen are escaped too: one that turns the direction of
    /// the text would show a line of the file as something it is not.
    private static func literal(_ text: String, quote: Unicode.Scalar) -> String {
        var result = String(quote)
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator:
                for unit in String(scalar).utf16 {
                    let digits = String(unit, radix: 16)
                    result += "\\u" + String(repeating: "0", count: 4 - digits.count) + digits
                }
            default:
                if scalar == quote || scalar == "\\" { result += "\\" }
                result.unicodeScalars.append(scalar)
            }
        }
        result.unicodeScalars.append(quote)
        return result
    }
}
