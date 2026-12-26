import BerryDriverKit
import Foundation

/// `TableRules` as the lines the Graph Explorer shows. What the server wrote
/// stays as it is; only the words around it are translated.
struct TableRulesText: Equatable {
    struct Line: Equatable, Identifiable {
        let id: Int
        let title: String
        let text: String
        /// Not enforced, not validated, or what the server did not give.
        let notes: [String]
    }

    struct Section: Equatable, Identifiable {
        let title: String
        let symbol: String
        let lines: [Line]
        var id: String { title }
    }

    let sections: [Section]
    let notes: [String]
    /// Whether the server did not give the table of a foreign key.
    let hidesTarget: Bool

    init(_ rules: TableRules) {
        hidesTarget = rules.foreignKeys.contains { $0.referencedTable == nil }
        typealias Entry = (title: String, text: String, notes: [String])
        func section(_ title: String, _ symbol: String, _ entries: [Entry]) -> Section? {
            guard !entries.isEmpty else { return nil }
            let lines = entries.enumerated().map { Line(id: $0.offset, title: $0.element.title, text: $0.element.text, notes: $0.element.notes) }
            return Section(title: title, symbol: symbol, lines: lines)
        }
        let view: [Entry] = rules.viewText.map { [("", $0.trimmingCharacters(in: .whitespacesAndNewlines), [])] } ?? []
        sections = [
            section(L("Constraints"), "checkmark.shield", rules.constraints.map(Self.entry)),
            section(L("Foreign keys"), "arrow.up.right", rules.foreignKeys.map(Self.entry)),
            section(L("Indexes"), "list.number", rules.indexes.map(Self.entry)),
            section(L("Column details"), "tablecells", rules.columns.map(Self.entry)),
            section(L("View query"), "eye", view),
        ].compactMap { $0 }
        notes = Self.unknown(rules.unknown)
    }

    private static func list(_ names: [String]) -> String { "(\(names.joined(separator: ", ")))" }

    private static func unknown(_ names: [String]?) -> [String] {
        guard let names, !names.isEmpty else { return [] }
        let fields = names.map(SchemaChangeText.ruleName).joined(separator: ", ")
        return [String(format: L("The server did not give: %@"), fields)]
    }

    private static func state(isEnforced: Bool?, isValidated: Bool?) -> [String] {
        var notes: [String] = []
        if isEnforced == false { notes.append(L("Not enforced")) }
        if isValidated == false { notes.append(L("Existing rows not checked")) }
        return notes
    }

    private static func entry(_ constraint: TableRules.Constraint) -> (String, String, [String]) {
        let kind = constraint.kind.rawValue.replacingOccurrences(of: "_", with: " ").uppercased()
        let columns = constraint.columns.map { " \(list($0))" } ?? ""
        var text = constraint.definition ?? kind + columns
        // Some servers give the condition without the word.
        if constraint.kind == .check, let definition = constraint.definition, !definition.uppercased().hasPrefix("CHECK") {
            text = "CHECK " + (definition.hasPrefix("(") ? definition : "(\(definition))")
        }
        let condition = state(isEnforced: constraint.isEnforced, isValidated: constraint.isValidated)
        return (constraint.name ?? "", text, condition + unknown(constraint.unknown))
    }

    private static func entry(_ key: TableRules.ForeignKey) -> (String, String, [String]) {
        let schema = key.referencedSchema.map { "\($0)." } ?? ""
        let target = key.referencedTable.map { "\(schema)\($0) \(list(key.referencedColumns))" }
        var text = "\(list(key.columns)) → \(target ?? "?")"
        if let action = key.onDelete { text += " ON DELETE \(action)" }
        if let action = key.onUpdate { text += " ON UPDATE \(action)" }
        let missing = [
            key.referencedTable == nil ? "referenced_table" : nil,
            key.onDelete == nil ? "on_delete" : nil, key.onUpdate == nil ? "on_update" : nil,
        ].compactMap { $0 }
        return (key.name ?? "", text, state(isEnforced: key.isEnforced, isValidated: key.isValidated) + unknown(missing))
    }

    private static func entry(_ index: TableRules.Index) -> (String, String, [String]) {
        let parts = index.parts.map { part in
            [part.text.isEmpty ? "?" : part.text, part.options].compactMap { $0 }.joined(separator: " ")
        }
        var text = [index.isUnique ? "UNIQUE" : nil, index.method, list(parts)].compactMap { $0 }.joined(separator: " ")
        if let included = index.included { text += " INCLUDE \(list(included))" }
        if let filter = index.filter { text += " WHERE \(filter)" }
        if let properties = index.properties { text += " " + properties.joined(separator: ", ") }
        return (index.name, text, (index.isValid == false ? [L("Not used by the server")] : []) + unknown(index.unknown))
    }

    private static func entry(_ column: TableRules.Column) -> (String, String, [String]) {
        var parts: [String] = []
        if let collation = column.collation { parts.append("COLLATE \(collation)") }
        if let generation = column.generation {
            parts.append("AS \(column.expression ?? "?") \(generation.rawValue.uppercased())")
        }
        if let identity = column.identity { parts.append(identity) }
        if let onUpdate = column.onUpdate { parts.append("ON UPDATE \(onUpdate)") }
        if column.isInvisible == true { parts.append("INVISIBLE") }
        if let comment = column.comment { parts.append("COMMENT \(comment)") }
        return (column.name, parts.joined(separator: " · "), unknown(column.unknown))
    }
}
