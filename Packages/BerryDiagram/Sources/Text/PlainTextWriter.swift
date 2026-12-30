import BerryDriverKit

/// Writes a diagram in plain words, for a reader that works through it table
/// by table: every table is a block of its own that names its schema and says
/// on both sides of a key what it leads to.
public struct PlainTextWriter: Sendable {
    public struct Table: Sendable {
        public let id: DiagramNodeID
        public let ref: TableRef
        fileprivate let index: Int
    }

    /// In the order of the text.
    public let tables: [Table]
    /// What the text leaves out of the diagram. Nil when it is all there.
    public let omissions: String?

    private let content: TextContent
    private var keys: [Int: [TextContent.Key]] = [:]
    private var guesses: [Int: [TextContent.Key]] = [:]
    /// The tables that refer to one, each once.
    private var children: [Int: [Int]] = [:]
    private static let childLimit = 30

    /// - Parameters:
    ///   - expanded: Tables that list every column.
    ///   - omittedTableCount: How many tables belong to the diagram and are
    ///     not in `model`.
    public init(_ model: DiagramModel, detail: DiagramDetail, expanded: Set<DiagramNodeID> = [], omittedTableCount: Int = 0) {
        content = TextContent(model, detail: detail, expanded: expanded, omittedTableCount: omittedTableCount)
        omissions = content.omissions
        tables = content.tables.enumerated().map { Table(id: $1.table.id, ref: $1.table.ref, index: $0) }
        for key in content.keys {
            keys[key.child, default: []].append(key)
            guard let parent = key.parent, parent != key.child else { continue }
            // The keys are in the order of their tables.
            if children[parent]?.last != key.child { children[parent, default: []].append(key.child) }
        }
        for guess in content.guesses { guesses[guess.child, default: []].append(guess) }
    }

    /// The whole diagram.
    public static func text(
        of model: DiagramModel, detail: DiagramDetail, expanded: Set<DiagramNodeID> = [], omittedTableCount: Int = 0
    ) -> WrittenDiagram {
        let writer = PlainTextWriter(model, detail: detail, expanded: expanded, omittedTableCount: omittedTableCount)
        var losses = TextLosses()
        writer.content.addLosses(to: &losses)
        let remarks = [writer.omissions.map { $0 + "." }, writer.content.remark].compactMap { $0 }
        let blocks = remarks + writer.tables.map { writer.text(of: $0) }
        return WrittenDiagram(text: blocks.map { $0 + "\n" }.joined(separator: "\n"), losses: losses.list)
    }

    /// One table with its columns and its keys.
    public func text(of table: Table) -> String {
        let written = content.tables[table.index]
        var lines = ["Table \(Self.name(of: table.ref))"]
        switch written.table.state {
        case .loaded, .group: break
        case .loading: lines.append("  Its columns are not read yet.")
        case .failed: lines.append("  Its columns could not be read.")
        case .noAccess: lines.append("  This account may not see its columns.")
        case .missing: lines.append("  It was gone when its columns were read.")
        }
        lines += written.columns.map { "  " + Self.line($0) }
        if let note = written.note { lines.append("  \(note), not listed here") }
        if written.listedPrimaryKey.count > 1 { lines.append("  primary key (\(Self.names(written.primaryKey)))") }
        for key in written.uniqueKeys {
            let name = key.name.map { ", " + Self.name($0) } ?? ""
            lines.append("  unique (\(Self.names(key.columns)))\(name)")
        }
        lines += (keys[table.index] ?? []).map { "  " + line($0) }
        for guess in guesses[table.index] ?? [] {
            lines.append("  \(guess.standing), not declared as a foreign key: \(Self.names(guess.constraint.pairs.map(\.column))) refers to \(target(of: guess))")
        }
        let referring = children[table.index] ?? []
        if !referring.isEmpty {
            let named = referring.prefix(Self.childLimit).map { Self.name(of: content.tables[$0].table.ref) }
            let further = referring.count > named.count ? " and \(referring.count - named.count) more" : ""
            lines.append("  referred to by \(named.joined(separator: ", "))\(further)")
        }
        return lines.joined(separator: "\n")
    }

    private static func line(_ column: DiagramColumn) -> String {
        var words = ["\(name(column.name)) \(type(column.type))"]
        if column.isPrimaryKey { words.append("primary key") }
        if column.isForeignKey { words.append("foreign key") }
        if !column.isNullable, !column.isPrimaryKey { words.append("not null") }
        return words.joined(separator: ", ")
    }

    private func line(_ key: TextContent.Key) -> String {
        let constraint = key.constraint
        var notes: [String] = []
        if let name = constraint.name, !name.isEmpty { notes.append(Self.name(name)) }
        if key.parent != nil {
            let child = key.cardinality.child == .zeroOrOne ? "at most one row" : "any number of rows"
            notes.append("\(child) here for each row there")
        }
        // What a server does without being told to is not worth a word.
        for (event, action) in [("delete", constraint.onDelete), ("update", constraint.onUpdate)] {
            guard let action, action != .noAction else { continue }
            var words = "on \(event) \(action.rawValue.lowercased())"
            if event == "delete", let columns = constraint.onDeleteColumns { words += " of \(Self.names(columns))" }
            notes.append(words)
        }
        if constraint.matchesPeriod { notes.append("matched by period") }
        if constraint.isEnforced == false {
            notes.append("not enforced")
        } else if key.hasUncheckedRows {
            notes.append("existing rows not checked")
        }
        if key.parent == nil, constraint.isTargetKnown { notes.append("that table is not in this text") }
        let list = notes.isEmpty ? "" : " (\(notes.joined(separator: "; ")))"
        return "\(Self.names(constraint.pairs.map(\.column))) refers to \(target(of: key))\(list)"
    }

    private func target(of key: TextContent.Key) -> String {
        guard key.constraint.isTargetKnown else { return "a table that this account may not see" }
        let columns = key.constraint.pairs.compactMap(\.referencedColumn)
        let table = Self.name(of: key.constraint.target)
        return columns.count == key.constraint.pairs.count && !columns.isEmpty ? "\(table) (\(Self.names(columns)))" : table
    }
}

extension PlainTextWriter {
    /// With its schema, so that two tables of one name are never the same.
    public static func name(of table: TableRef) -> String {
        [table.database, table.name].compactMap { $0 }.map { name($0) }.joined(separator: ".")
    }

    /// A name on one line, in quotes where it could be taken for something
    /// else. A table can be called anything, also a sentence that reads like
    /// an instruction.
    public static func name(_ text: String) -> String {
        if !text.isEmpty, text.unicodeScalars.allSatisfy(isPlain) { return text }
        return "\"" + visible(text).replacing("\"", with: "\"\"") + "\""
    }

    static func names(_ names: [String]) -> String { names.map { name($0) }.joined(separator: ", ") }

    /// The type without the labels of an ENUM, which are data.
    public static func type(_ text: String) -> String {
        guard let quote = text.firstIndex(of: "'") else { return visible(text) }
        return visible(String(text[..<quote])) + "…)"
    }

    private static func isPlain(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "_" || scalar == "$" { return true }
        let properties = scalar.properties
        return properties.isAlphabetic || properties.numericType != nil || properties.generalCategory == .nonspacingMark
    }

    /// One that turns the direction of the text would show it as something
    /// it is not.
    private static func visible(_ text: String) -> String {
        var line = ""
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: line.unicodeScalars.append(" ")
            default: line.unicodeScalars.append(scalar)
            }
        }
        return line
    }
}
