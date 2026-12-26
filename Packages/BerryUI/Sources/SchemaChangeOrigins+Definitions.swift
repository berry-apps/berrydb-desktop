import BerryCore
import BerryGraph
import Foundation

extension SchemaChangeOrigins {
    /// Whether the text writes what the row shows. A statement that has the
    /// right name can have made another index or view than the one that was
    /// found, which somebody else then changed again.
    static func confirms(_ written: WrittenDefinition?, _ row: SchemaChangeRow) -> Bool {
        // A name alone, as of what is renamed.
        guard let written, row.kind != .removed else { return true }
        switch row.subject {
        case .index:
            // One that is not unique is shown without the word.
            let shown = row.attributes.map(\.name)
            if row.kind == .added, shown.contains(.columns), !shown.contains(.unique), written.says("UNIQUE") { return false }
            return row.attributes.allSatisfy { confirmsIndex(written, $0) }
        case .constraint(let part, _): return row.attributes.allSatisfy { confirmsConstraint(written, part, $0) }
        case .foreignKey(let text):
            return confirmsTarget(written, text) && row.attributes.allSatisfy { confirmsKey(written, $0) }
        case .viewQuery:
            return row.attributes.allSatisfy { attribute in
                guard case .text(let after) = attribute.after else { return false }
                return written.isQuery(after)
            }
        case .column, .options, .columnOrder, .earlierDefinitionGone, .unspecified: return true
        }
    }

    private static func confirmsIndex(_ written: WrittenDefinition, _ attribute: SchemaChangeRow.Attribute) -> Bool {
        switch (attribute.name, attribute.after) {
        case (.columns, .text(let columns)): return written.lists(columns)
        case (.unique, .flag(let isUnique)): return isUnique == (written.says("UNIQUE") || written.says("PRIMARY"))
        case (.rule("filter"), .text(let condition)): return written.hasCondition(condition, ofIndex: true)
        case (.rule("included"), .text(let columns)): return written.says("INCLUDE (\(columns))")
        case (.rule("method"), .text(let method)):
            if written.says("USING") { return written.says("USING \(method)") }
            // Without a word for it a text means the usual one. A columnstore
            // index is NONCLUSTERED too when the text does not say more.
            if written.says("CLUSTERED") || written.says("COLUMNSTORE") {
                return written.says(method) && (written.says("COLUMNSTORE") == method.uppercased().contains("COLUMNSTORE"))
            }
            return usualMethods.contains(method.lowercased()) || written.says(method)
        default: return false
        }
    }

    /// What PostgreSQL and MySQL, and what SQL Server build when the text does
    /// not say
    /// (https://www.postgresql.org/docs/current/sql-createindex.html,
    /// https://dev.mysql.com/doc/refman/8.4/en/create-index.html,
    /// https://learn.microsoft.com/en-us/sql/t-sql/statements/create-index-transact-sql).
    private static let usualMethods: Set<String> = ["btree", "nonclustered"]

    private static func confirmsConstraint(
        _ written: WrittenDefinition, _ part: TableRuleChange.Part, _ attribute: SchemaChangeRow.Attribute
    ) -> Bool {
        switch (attribute.name, attribute.after) {
        case (.columns, .text(let columns)): return part == .check || written.lists(columns)
        // Of the others the columns say it all.
        case (.rule("definition"), .text(let text)):
            return part == .check ? written.hasCondition(text) : part == .unique || part == .primaryKey
        default: return confirmsState(written, attribute)
        }
    }

    private static func confirmsKey(_ written: WrittenDefinition, _ attribute: SchemaChangeRow.Attribute) -> Bool {
        let event: String
        switch attribute.name {
        // They stand in the name of the row.
        case .columns, .rule("references"): return true
        case .rule("on_delete"): event = "ON DELETE"
        case .rule("on_update"): event = "ON UPDATE"
        default: return confirmsState(written, attribute)
        }
        guard case .text(let action) = attribute.after else { return false }
        return written.says("\(event) \(action)") || action == "NO ACTION" && !written.says(event)
    }

    /// Whether a rule is enforced, and was checked for the rows there are.
    private static func confirmsState(_ written: WrittenDefinition, _ attribute: SchemaChangeRow.Attribute) -> Bool {
        let isOff = written.says("NOCHECK CONSTRAINT")
        switch (attribute.name, attribute.after) {
        case (.rule("enforced"), .flag(true)):
            return written.says("CHECK CONSTRAINT") || written.says("ENFORCED") && !written.says("NOT ENFORCED")
        case (.rule("enforced"), .flag(false)): return isOff || written.says("NOT ENFORCED")
        case (.rule("validated"), .flag(true)): return written.says("VALIDATE CONSTRAINT")
        case (.rule("validated"), .flag(false)): return isOff || written.says("NOT VALID")
        default: return false
        }
    }

    /// `text` is `column → table.column`, or `(column, …) → table (column, …)`
    /// for the whole key.
    private static func confirmsTarget(_ written: WrittenDefinition, _ text: String) -> Bool {
        guard let arrow = text.range(of: " → ") else { return false }
        let target = String(text[arrow.upperBound...])
        var table = target
        var columns = ""
        if target.hasSuffix(")"), let open = target.range(of: " (", options: .backwards) {
            table = String(target[..<open.lowerBound])
            columns = String(target[open.upperBound...].dropLast())
        } else if let dot = target.lastIndex(of: ".") {
            table = String(target[..<dot])
            columns = String(target[target.index(after: dot)...])
        }
        let names = table.components(separatedBy: ".")
        guard let name = names.last, names.count < 3 else { return false }
        return written.refers(toTable: name, schema: names.count == 2 ? names[0] : nil, columns: columns)
    }
}
