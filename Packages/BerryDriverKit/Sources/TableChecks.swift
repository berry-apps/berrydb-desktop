/// A check of a table, cut into what a designer shows and what it has to
/// give back when it replaces the check.
public struct TableCheck: Sendable, Hashable {
    /// Nil for a check that is a part of its column.
    public var name: String?
    /// The condition in the server's own words. Nil when the server has the
    /// check and did not give its text.
    public var condition: String?
    /// The column whose definition holds it, as on MariaDB.
    public var ownColumn: String?
    /// What it is beyond its name and condition, in the words of SQL, such as
    /// NOT VALID.
    public var extras: [String]
    /// Why the condition as it was read cannot be written back, as in
    /// `ColumnDefinition.Obstacle.attribute`. No part of the check.
    public var obstacle: String?

    public init(name: String?, condition: String?, ownColumn: String? = nil, extras: [String] = []) {
        self.name = name
        self.condition = condition
        self.ownColumn = ownColumn
        self.extras = extras
    }
}

/// For an engine that adds and drops the keys and checks of a table that is
/// there already.
public protocol TableCheckReading: TableRulesReading {
    /// False where a unique constraint is kept as its index alone.
    var hasUniqueConstraints: Bool { get }

    /// Every check of the table, or nil when the server did not list them.
    /// - Parameter rules: what `rulesWithoutKeys` answered for the table.
    func checks(of table: TableRef, in rules: TableRules) async throws -> [TableCheck]?
}

extension TableCheck {
    /// Cuts `CHECK (condition) NO INHERIT NOT VALID` into the condition and
    /// what follows it. Nil for a text that does not begin like that.
    package init?(name: String?, clause: String, ownColumn: String? = nil, readsBackslashes: Bool = false) {
        let tokens = CatalogToken.all(in: clause, readsBackslashes: readsBackslashes)
        guard tokens.first?.isWord("CHECK") == true, tokens.dropFirst().first?.text == "(" else { return nil }
        var depth = 0
        let end = tokens.firstIndex { token in
            if token.text == "(" { depth += 1 }
            if token.text == ")" { depth -= 1 }
            return depth == 0 && token.text == ")"
        }
        guard let end, end > 2 else { return nil }
        let rest = tokens[(end + 1)...]
        self.init(
            name: name, condition: tokens[2..<end].sourceText, ownColumn: ownColumn,
            extras: rest.isEmpty ? [] : [rest.sourceText]
        )
    }
}
