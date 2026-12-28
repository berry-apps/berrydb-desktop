import BerryDriverKit

extension TableRules {
    /// What a constraint or foreign key does not hold for, in the words of SQL.
    public enum State: String, Sendable {
        case notEnforced = "NOT ENFORCED"
        /// Existing rows were not checked.
        case notValidated = "NOT VALID"
    }

    fileprivate static func states(isEnforced: Bool?, isValidated: Bool?) -> [State] {
        [isEnforced == false ? .notEnforced : nil, isValidated == false ? .notValidated : nil].compactMap { $0 }
    }

    fileprivate static func list(_ names: [String]) -> String { "(\(names.joined(separator: ", ")))" }
}

extension TableRules.Constraint {
    public var states: [TableRules.State] { TableRules.states(isEnforced: isEnforced, isValidated: isValidated) }

    /// The constraint without its name, to read and not to run:
    /// `PRIMARY KEY (id)`, `CHECK (total > 0)`.
    public var wording: String {
        guard let definition else { return kind.wording + (columns.map { " \(TableRules.list($0))" } ?? "") }
        // Some servers give the condition of a check without the word.
        guard kind == .check, !definition.uppercased().hasPrefix("CHECK") else { return definition }
        // MySQL and MariaDB alone write a backslash before a quote, and the
        // constraint does not say which server it is from.
        let isWhole = [false, true].contains { CatalogToken.all(in: definition, readsBackslashes: $0).insideParentheses != nil }
        return "CHECK " + (isWhole ? definition : "(\(definition))")
    }

    /// PostgreSQL ends the definition with the state, and with NOT VALID only
    /// where the constraint is enforced (`pg_get_constraintdef_worker` in
    /// https://github.com/postgres/postgres/blob/REL_18_STABLE/src/backend/utils/adt/ruleutils.c).
    public var wordingWithStates: String {
        let words = states.map(\.rawValue)
        let saysState = words.contains { wording.hasSuffix(" \($0)") }
        return saysState ? wording : ([wording] + words).joined(separator: " ")
    }
}

extension TableRules.Constraint.Kind {
    fileprivate var wording: String {
        switch self {
        case .primaryKey: "PRIMARY KEY"
        case .unique: "UNIQUE"
        case .check: "CHECK"
        case .exclusion: "EXCLUDE"
        }
    }
}

extension TableRules.ForeignKey {
    public var states: [TableRules.State] { TableRules.states(isEnforced: isEnforced, isValidated: isValidated) }

    /// The key without its name:
    /// `(customer_id) → shop.customers (id) ON DELETE CASCADE`. A question
    /// mark stands for a table that the account may not see.
    public var wording: String {
        let target = referencedTable.map { table in
            [referencedSchema, table].compactMap { $0 }.joined(separator: ".") + " " + TableRules.list(referencedColumns)
        }
        var text = "\(TableRules.list(columns)) → \(target ?? "?")"
        if let onDelete { text += " ON DELETE \(onDelete)" }
        if let onUpdate { text += " ON UPDATE \(onUpdate)" }
        return text
    }

    public var wordingWithStates: String { ([wording] + states.map(\.rawValue)).joined(separator: " ") }
}
