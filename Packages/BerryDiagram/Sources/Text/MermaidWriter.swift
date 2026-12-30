import BerryDriverKit

/// Writes a diagram as a Mermaid entity relationship diagram.
///
/// The text keeps to what Mermaid 11.12 reads, because the viewers of
/// repositories and wikis are behind the newest release, and one word a
/// viewer does not know costs the whole drawing. Left out for that reason:
/// `type?` for a column that may be null (11.16) and commas, dots and
/// backticks in the type or the name of a column (11.16 and 11.17). Grammar:
/// https://github.com/mermaid-js/mermaid/blob/mermaid%4011.17.2/packages/mermaid/src/diagrams/er/parser/erDiagram.jison
public enum MermaidWriter {
    /// Mermaid draws a message in place of a longer text, unless the page
    /// that draws it raises `maxTextSize`
    /// (https://mermaid.js.org/config/schema-docs/config.html#maxtextsize).
    static let drawnLength = 50_000

    /// - Parameters:
    ///   - detail: The columns to list. At `.names` the text has the tables and the
    ///     relationships.
    ///   - expanded: Tables that list every column.
    ///   - omittedTableCount: How many tables belong to the diagram and are
    ///     not in `model`.
    public static func text(
        of model: DiagramModel, detail: DiagramDetail, expanded: Set<DiagramNodeID> = [], omittedTableCount: Int = 0
    ) -> WrittenDiagram {
        let content = TextContent(model, detail: detail, expanded: expanded, omittedTableCount: omittedTableCount)
        var losses = TextLosses()
        content.addLosses(to: &losses)

        var distinct = DistinctNames()
        let names = content.tables.map { table in
            let name = MermaidText.visible(table.name)
            let written = distinct.distinct(name)
            if written != table.name || !MermaidText.isDrawnAsItIs(table.name) { losses.add(.names, table.name) }
            return MermaidText.entity(written)
        }
        if !content.hasSeveralSchemas, let schema = content.tables.first?.table.ref.database {
            losses.add(.schemaName, schema)
        }

        // A title is in the drawing, where a comment is not
        // (https://mermaid.js.org/config/configuration.html#frontmatter-config).
        var lines = (content.omissions.map { ["---", "title: '\($0)'", "---"] } ?? []) + ["erDiagram"]
        if let remark = content.remark { lines.append("    %% " + remark) }
        for (table, name) in zip(content.tables, names) {
            lines += entity(table, name: name)
            addLosses(of: table, to: &losses)
        }
        let selfReferences = Dictionary(grouping: content.keys.filter { $0.parent == $0.child }, by: \.child)
        for key in content.keys {
            guard let parent = key.parent else {
                lines.append("    %% " + unplaced(key, in: content))
                continue
            }
            let label = MermaidText.quoted(label(of: key, parent: content.tables[parent]))
            lines.append("    \(names[parent]) \(ends(of: key)) \(names[key.child]) : \(label)")
            addLosses(of: key, to: &losses)
            if parent == key.child, selfReferences[parent, default: []].count > 1 { losses.add(.severalSelfReferences, key.name) }
        }
        // A dotted line can also be that of a key in other diagrams, so the
        // label says what it is.
        for guess in content.guesses {
            let standing = " (\(guess.standing), no foreign key)"
            guard let parent = guess.parent else {
                if guess.isConfirmed { lines.append("    %% " + unplaced(guess, in: content) + standing) }
                continue
            }
            let label = MermaidText.quoted(TextContent.list(guess.constraint.pairs.map(\.column)) + standing)
            lines.append("    \(names[parent]) |o..o{ \(names[guess.child]) : \(label)")
        }

        let text = lines.joined(separator: "\n") + "\n"
        if text.utf16.count > drawnLength { losses.add(.tooLongToDraw) }
        return WrittenDiagram(text: text, losses: losses.list)
    }

    private static func entity(_ table: TextContent.Table, name: String) -> [String] {
        // An empty block is not in the documentation; the name alone is.
        guard !table.columns.isEmpty else { return ["    " + name] }
        let unique = Set(table.uniqueKeys.filter { $0.columns.count == 1 }.map { $0.columns[0].spelledOut })
        let columns = table.columns.map { column in
            let type = MermaidText.typeWord(column.type), word = MermaidText.columnWord(column.name)
            var line = "        \(type.word) \(word.word)"
            let keys = [
                column.isPrimaryKey ? "PK" : nil, column.isForeignKey ? "FK" : nil,
                unique.contains(column.name.spelledOut) ? "UK" : nil,
            ].compactMap { $0 }
            if !keys.isEmpty { line += " " + keys.joined(separator: ", ") }
            let comment = [word.original, type.original].compactMap { $0 }
            if !comment.isEmpty { line += " " + MermaidText.quoted(comment.joined(separator: ", ")) }
            return line
        }
        return ["    \(name) {"] + columns + (table.note.map { ["        %% " + $0] } ?? []) + ["    }"]
    }

    /// The parent on the left. The outer character of an end is the highest
    /// number of rows, the inner one the lowest.
    ///
    /// The line is solid throughout. Mermaid also has a dashed one for a
    /// child that can exist without its parent, which the parent's end says
    /// already.
    private static func ends(of key: TextContent.Key) -> String {
        // A row with a PERIOD can need several parents to cover it.
        let parent = switch (key.constraint.matchesPeriod, key.needsParent) {
        case (false, true): "||"
        case (false, false): "|o"
        case (true, true): "}|"
        case (true, false): "}o"
        }
        return parent + "--" + (key.cardinality.child == .zeroOrOne ? "o|" : "o{")
    }

    /// The key's columns, those it refers to where they are not the parent's
    /// primary key as the drawing lists it, from top to bottom, and what the
    /// ends do not show.
    private static func label(of key: TextContent.Key, parent: TextContent.Table) -> String {
        let pairs = key.constraint.pairs
        var label = TextContent.list(pairs.map(\.column))
        if pairs.count > 1, let name = key.constraint.name { label = name + " " + label }
        let referenced = pairs.compactMap(\.referencedColumn)
        if referenced.count == pairs.count, referenced.map(\.spelledOut) != parent.listedPrimaryKey.map(\.spelledOut) {
            label += " → " + TextContent.list(referenced)
        }
        let remarks = [
            key.constraint.matchesPeriod ? "by period" : nil,
            key.constraint.isEnforced == false ? "not enforced" : nil,
            key.hasUncheckedRows ? "existing rows not checked" : nil,
        ].compactMap { $0 }
        return remarks.isEmpty ? label : label + " (" + remarks.joined(separator: ", ") + ")"
    }

    /// A relationship would add a card for the parent, which the diagram does
    /// not have.
    private static func unplaced(_ key: TextContent.Key, in content: TextContent) -> String {
        let name = MermaidText.quoted(key.name)
        guard key.constraint.isTargetKnown else { return "\(name) refers to a table that is not known" }
        return "\(name) refers to \(MermaidText.quoted(content.name(of: key.constraint.target))), which is not on this diagram"
    }

    private static func addLosses(of table: TextContent.Table, to losses: inout TextLosses) {
        for column in table.columns {
            if column.isNullable { losses.add(.nullability, table.name + "." + column.name) }
            // A column without a type has a word that says so.
            let isTypeDrawn = column.type.isEmpty || MermaidText.isDrawnAsItIs(column.type)
            if !isTypeDrawn || !MermaidText.isDrawnAsItIs(column.name) { losses.add(.names, table.name + "." + column.name) }
        }
        for key in table.uniqueKeys where key.columns.count > 1 {
            losses.add(.uniqueKeys, table.name + "." + TextContent.list(key.columns))
        }
    }

    private static func addLosses(of key: TextContent.Key, to losses: inout TextLosses) {
        if key.constraint.pairs.contains(where: { $0.referencedColumn == nil }) { losses.add(.keyColumnsNotKnown, key.name) }
        if let name = key.constraint.name, !name.isEmpty {
            if key.constraint.pairs.count == 1 {
                losses.add(.keyNames, key.name)
            } else if !MermaidText.isDrawnAsItIs(name) {
                losses.add(.names, key.name)
            }
        }
        let actions = [key.constraint.onDelete, key.constraint.onUpdate].compactMap { $0 }
        if actions.contains(where: { $0 != .noAction }) { losses.add(.actions, key.name) }
    }
}

/// Names from a database as words and quoted text of an entity relationship
/// diagram.
///
/// A character that means something to Mermaid is written as an entity code,
/// `#34;` for a double quote
/// (https://mermaid.js.org/syntax/flowchart.html#entity-codes-to-escape-characters).
/// The code is replaced before the text is parsed and turned back in the
/// drawing. Version 11 shows the code itself where a page sets `htmlLabels`
/// to false (https://github.com/mermaid-js/mermaid/issues/7015).
enum MermaidText {
    /// Words that the grammar reads as something else where the name of a
    /// table can be, in any case.
    private static let reserved: Set<String> = [
        "accdescr", "acctitle", "class", "classdef", "end", "erdiagram", "many", "one", "only", "optionally",
        "style", "subgraph", "title", "to", "u", "zero",
    ]

    /// The name of a table: as it is where it is plain, quoted otherwise.
    static func entity(_ name: String) -> String {
        let scalars = name.unicodeScalars
        guard let first = scalars.first, first.properties.isAlphabetic, scalars.last != "_",
              scalars.allSatisfy({ $0.isASCIILetterOrDigit || $0 == "_" }), !reserved.contains(name.lowercased()),
              // `wind_direction` with `tb_stats` in the next line is read as
              // `direction TB`, and both tables are gone.
              !name.lowercased().hasSuffix("direction")
        else { return quoted(name) }
        return name
    }

    /// A control character as its code, which a drawing cannot show otherwise.
    static func visible(_ name: String) -> String {
        name.orNoName.unicodeScalars.map { scalar in
            scalar.properties.generalCategory == .control ? "\\u{\(String(scalar.value, radix: 16))}" : String(scalar)
        }.joined()
    }

    /// False for a name that `visible` changes, and for one with a pair of
    /// letters that Mermaid puts in the place of `&` and `;` while it reads
    /// the text, and turns back in the drawing
    /// (https://github.com/mermaid-js/mermaid/blob/mermaid%4011.17.2/packages/mermaid/src/utils.ts,
    /// `decodeEntities`).
    static func isDrawnAsItIs(_ name: String) -> Bool {
        let placeholders = ["\u{FB02}\u{B0}", "\u{B6}\u{DF}"]
        return visible(name) == name && !placeholders.contains { name.unicodeScalars.contains($0.unicodeScalars) }
    }

    static func quoted(_ text: String) -> String {
        let scalars = Array(visible(text).unicodeScalars)
        var result = "\""
        for (index, scalar) in scalars.enumerated() {
            let isSafe = switch scalar {
            // Emphasis in Markdown, unless letters are on both sides.
            case "_": isInsideWord(index, of: scalars)
            // Version 11 cannot draw a name of nothing but spaces. And the
            // grammar looks for `direction TB` everywhere in a line, also
            // between quotes.
            case " ": scalars.indices.dropFirst().dropLast().contains(index) && !endsWithDirection(scalars[..<index])
            // An item of a list in Markdown.
            case "-": index > 0
            case ".", ",", "(", ")", "/", "'", "→": true
            default: isLetterOrDigit(scalar)
            }
            if isSafe { result.unicodeScalars.append(scalar) } else { result += "#\(scalar.value);" }
        }
        return result + "\""
    }

    /// The type of a column, which cannot be quoted. `original` is what to
    /// put into the comment, nil where the word says it all.
    static func typeWord(_ type: String) -> (word: String, original: String?) {
        guard !type.isEmpty else { return ("untyped", nil) }
        // `numeric(10,2)` is read as `numeric` in every version, and
        // `character varying(20)` as `character_varying(20)`.
        let spaced = type.replacing(" ", with: "_")
        if isAttributeWord(spaced) { return (spaced, isEmphasis(spaced) ? type : nil) }
        let base = type.prefix { $0 != "(" }
        return (attributeWord(from: base.isEmpty ? type[...] : base), type)
    }

    static func columnWord(_ name: String) -> (word: String, original: String?) {
        if isAttributeWord(name) { return (name, isEmphasis(name) ? name : nil) }
        return (attributeWord(from: name[...]), visible(name))
    }

    /// Drawn as emphasis, without the underscores: `__v__` and `a-__v__` by
    /// version 11, `_loaded_at` by version 13.
    private static func isEmphasis(_ word: String) -> Bool {
        word.split { "-()[]".contains($0) }.drop { !$0.hasPrefix("_") }.joined().dropFirst().contains("_")
    }

    /// Letters outside ASCII are read from 11.12 on, those of the basic
    /// plane. The documentation has a type and a name start with a letter;
    /// the grammar takes an underscore too.
    private static func isAttributeWord(_ word: String) -> Bool {
        guard let first = word.unicodeScalars.first, first == "_" || isAttributeLetter(first), !startsWithKeyWord(word)
        else { return false }
        return word.unicodeScalars.allSatisfy { scalar in
            switch scalar {
            case "_", "-", "(", ")", "[", "]", "0"..."9": true
            default: isAttributeLetter(scalar)
            }
        }
    }

    private static func attributeWord(from text: Substring) -> String {
        var word = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if isAttributeLetter(scalar) || scalar.isASCIILetterOrDigit {
                word.append(scalar)
            } else if word.last != "_" {
                word.append("_")
            }
        }
        let result = String(word)
        return isAttributeWord(result) ? result : "_" + result
    }

    /// `PK`, `FK` and `UK` mark a key, in any case and also in front of a
    /// character that is not part of a word: `pk-id` is `pk` and a rest that
    /// cannot be read.
    private static func startsWithKeyWord(_ word: String) -> Bool {
        let start = word.unicodeScalars.prefix { $0.isASCIILetterOrDigit || $0 == "_" }
        return ["pk", "fk", "uk"].contains(String(String.UnicodeScalarView(start)).lowercased())
    }

    private static func isAttributeLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "0"..."9": false
        case "\u{0}"..."\u{7F}": scalar.isASCIILetterOrDigit
        case "\u{C0}"..."\u{FFFF}": isLetterOrDigit(scalar)
        default: false
        }
    }

    private static func isLetterOrDigit(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .nonspacingMark,
             .spacingMark, .decimalNumber: true
        default: false
        }
    }

    private static func isInsideWord(_ index: Int, of scalars: [Unicode.Scalar]) -> Bool {
        let before = scalars[..<index].last { $0 != "_" }, after = scalars[index...].first { $0 != "_" }
        guard let before, let after else { return false }
        return isLetterOrDigit(before) && isLetterOrDigit(after)
    }

    private static func endsWithDirection(_ scalars: ArraySlice<Unicode.Scalar>) -> Bool {
        String(String.UnicodeScalarView(scalars.suffix("direction".count))).lowercased() == "direction"
    }
}
