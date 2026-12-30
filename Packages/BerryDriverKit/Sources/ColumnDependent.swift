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
        /// The column goes and this stays, and then it fails or gives another
        /// result.
        case broken
        /// It goes or it keeps the column, and what is known of the server
        /// does not say which.
        case unsettled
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
    /// For a constraint, all columns it uses. Nil when they are not known.
    public var columns: [String]?
    /// For a constraint that is written at a column, that column. It belongs
    /// to it, whatever else it uses.
    public var owners: [String]?
    /// The table it belongs to when that is another one, which loses the
    /// column too: a partition or a child. In the words of the server.
    public var table: String?
    /// False for a constraint that goes together with all its columns: no
    /// value is left that it could refuse.
    public var losesRule = true
    /// The function, procedure or trigger it is. Nil for all else, and where
    /// the server does not tell.
    public var routine: RoutineID?

    public init(
        column: String, kind: Kind, name: String, outcome: Outcome? = nil, isCertain: Bool = true, columns: [String]? = nil,
        owners: [String]? = nil
    ) {
        self.column = column
        self.kind = kind
        self.name = name
        self.outcome = outcome
        self.isCertain = isCertain
        self.columns = columns
        self.owners = owners
    }
}

extension TableRules {
    /// What may use one of `columns`, by the names in the texts of the rules.
    /// For a server that keeps no list of it. The columns an index consists
    /// of are left out, since `IndexInfo` has them.
    ///
    /// `quotesNames` is for MySQL and MariaDB, which quote every name of a
    /// column, so that a bare word such as `date` in `cast(… as date)` is none.
    public func dependents(of columns: [String], quotesNames: Bool = false) -> [ColumnDependent] {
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
            let names = tokens.filter { $0.kind == .quotedName || ($0.kind == .word && !quotesNames) }
            let named = Set(names.map { $0.name.lowercased() })
            let certain = Set(listed.map { $0.lowercased() })
            let used = columns.filter { certain.contains($0.lowercased()) || named.contains($0.lowercased()) }
            for column in columns where column != own {
                let isListed = certain.contains(column.lowercased())
                guard isListed || !isWhole || used.contains(column) else { continue }
                var dependent = ColumnDependent(
                    column: column, kind: kind, name: name, outcome: isListed ? outcome : nil, isCertain: isListed
                )
                if kind == .constraint {
                    dependent.columns = isWhole ? used : nil
                    dependent.owners = listed.isEmpty ? nil : listed
                }
                found.append(dependent)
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
            // SQLite and MariaDB drop the check that is written at a column
            // with that column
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
