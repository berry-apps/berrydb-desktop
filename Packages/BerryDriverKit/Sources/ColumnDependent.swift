import Foundation

/// Something that uses a column and is an object of its own, such as an index
/// with the column in its condition. The statement that removes the column
/// does not name it.
public struct ColumnDependent: Sendable, Hashable {
    public enum Kind: String, Sendable, Hashable, CaseIterable {
        case index, uniqueIndex, constraint, statistics, generatedColumn
        /// `name` says what it is, in the words of the server.
        case other
    }

    /// What the server does with it when the column is removed.
    public enum Outcome: Sendable, Hashable {
        /// It goes too, and the server does not say so.
        case removed
        /// The server does not remove the column while this is there.
        case refused
    }

    /// By the name it has on the server.
    public let column: String
    public let kind: Kind
    /// The text of one without a name.
    public let name: String
    /// Nil where the texts do not tell and the engine decides.
    public var outcome: Outcome?
    /// False when the name of the column was only found in a text, where it
    /// can stand for something else, or when that text was not given.
    public var isCertain: Bool

    public init(column: String, kind: Kind, name: String, outcome: Outcome? = nil, isCertain: Bool = true) {
        self.column = column
        self.kind = kind
        self.name = name
        self.outcome = outcome
        self.isCertain = isCertain
    }
}

extension TableRules {
    /// What may use one of `columns`, by the names in the texts of the rules.
    /// For a server that keeps no list of it. The columns an index consists
    /// of are left out, since `IndexInfo` has them.
    public func dependents(of columns: [String]) -> [ColumnDependent] {
        var found: [ColumnDependent] = []
        func look(
            in texts: [String], isWhole: Bool, kind: ColumnDependent.Kind, name: String, listed: [String] = [],
            outcome: ColumnDependent.Outcome? = nil, except own: String? = nil
        ) {
            // MySQL writes a quote inside a string of an expression as `\'`,
            // which ends the string for an engine that doubles it. Read both
            // ways, no name is missed.
            let readings = texts + texts.filter { $0.contains("\\'") }.map { $0.replacingOccurrences(of: "\\'", with: "") }
            let tokens = readings.flatMap { CatalogToken.all(in: $0) }
            let named = Set(tokens.filter { $0.kind == .word || $0.kind == .quotedName }.map { $0.name.lowercased() })
            let certain = Set(listed.map { $0.lowercased() })
            for column in columns where column != own {
                let key = column.lowercased()
                if certain.contains(key) {
                    found.append(ColumnDependent(column: column, kind: kind, name: name, outcome: outcome))
                } else if named.contains(key) || !isWhole {
                    found.append(ColumnDependent(column: column, kind: kind, name: name, isCertain: false))
                }
            }
        }
        for index in indexes {
            let expressions = index.parts.filter { $0.isExpression == true }.map(\.text)
            look(
                in: expressions + [index.filter].compactMap { $0 }, isWhole: index.unknown == nil,
                kind: index.isUnique ? .uniqueIndex : .index, name: index.name, listed: index.included ?? []
            )
        }
        for constraint in constraints where constraint.kind == .check || constraint.kind == .exclusion {
            // An engine that says which columns a check belongs to removes it
            // with them: PostgreSQL, and SQLite for the check of one column
            // (https://www.sqlite.org/lang_altertable.html#altertabdropcol).
            look(
                in: [constraint.definition].compactMap { $0 }, isWhole: constraint.unknown == nil, kind: .constraint,
                name: constraint.name ?? constraint.definition ?? "CHECK", listed: constraint.columns ?? [], outcome: .removed
            )
        }
        for column in self.columns where column.generation != nil {
            look(
                in: [column.expression].compactMap { $0 }, isWhole: column.expression != nil, kind: .generatedColumn,
                name: column.name, except: column.name
            )
        }
        return found
    }
}
