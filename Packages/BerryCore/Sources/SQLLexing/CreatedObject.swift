import BerryDriverKit

/// The object a `CREATE` or `ALTER` makes or changes, for a confirmation.
public struct CreatedObject: Hashable, Sendable {
    public enum Change: Hashable, Sendable {
        case creates
        /// `CREATE OR REPLACE` and `CREATE OR ALTER`.
        case createsOrReplaces
        case changes
    }

    public let change: Change
    /// The kind and the name as written, such as `FUNCTION sales.total`.
    public let name: String

    /// Nil when `statement` is another one, or its name cannot be told.
    public init?(_ statement: String, driver: DriverID?) {
        let tokens = SQLLexer.lex(statement, driver: driver).statements.first?.tokens ?? []
        func word(_ index: Int) -> String? {
            guard tokens.indices.contains(index), tokens[index].kind == .word else { return nil }
            return tokens[index].text(in: statement).uppercased()
        }
        switch word(0) {
        case "CREATE": change = ["REPLACE", "ALTER"].contains(word(2)) && word(1) == "OR" ? .createsOrReplaces : .creates
        case "ALTER": change = .changes
        default: return nil
        }
        var index = 1
        while let next = word(index), !Self.kinds.contains(next) {
            switch next {
            // `ALGORITHM = MERGE` and `SQL SECURITY INVOKER` of MySQL.
            case "ALGORITHM", "SQL": index += 3
            // An account takes up to five tokens.
            case "DEFINER":
                let rest = tokens.indices.dropFirst(index + 1).prefix(6)
                guard let after = rest.first(where: { word($0) == "SQL" || Self.kinds.contains(word($0) ?? "") }) else {
                    return nil
                }
                index = after
            case _ where Self.modifiers.contains(next): index += 1
            // Another kind, such as a publication, can name a table later.
            default: return nil
            }
        }
        guard var kind = word(index) else { return nil }
        var start = index + 1
        if kind == "EVENT", word(start) == "TRIGGER" {
            kind = "EVENT TRIGGER"
            start += 1
        }
        while let next = word(start), ["IF", "NOT", "EXISTS", "CONCURRENTLY", "ONLY"].contains(next) { start += 1 }
        guard tokens.indices.contains(start), !["ON", "ALL", "AUTHORIZATION", "SCOPED", "CURRENT"].contains(word(start)) else {
            return nil
        }
        // Kinds of SQL Server that begin with the word for another one. A
        // database can still have the name `audit`.
        switch (kind, word(start), word(start + 1)) {
        case ("DATABASE", "AUDIT", "SPECIFICATION"), ("DATABASE", "ENCRYPTION", "KEY"): return nil
        case ("SCHEMA", "COLLECTION", _) where word(index - 1) == "XML": return nil
        case ("EVENT", _, _) where driver == .sqlserver: return nil
        default: break
        }
        // A name of SQL Server can have `#` and `@` in it, such as `load#1`,
        // where a token of its own begins
        // (https://learn.microsoft.com/en-us/sql/relational-databases/databases/database-identifiers).
        func endOfPart(from first: Int) -> Int {
            var end = first
            guard driver == .sqlserver, tokens[first].kind == .word else { return end }
            while end + 1 < tokens.count, tokens[end + 1].range.lowerBound == tokens[end].range.upperBound,
                  [.word, .punctuation("#"), .punctuation("@")].contains(tokens[end + 1].kind) { end += 1 }
            return end
        }
        var end = endOfPart(from: start)
        // The parts of the name, joined by periods.
        while end + 2 < tokens.count, tokens[end + 1].kind == .punctuation(".") { end = endOfPart(from: end + 2) }
        switch tokens[start].kind {
        case .word, .quotedIdentifier: break
        default: return nil
        }
        name = (kind == "PROC" ? "PROCEDURE" : kind) + " " + statement[tokens[start].range.lowerBound..<tokens[end].range.upperBound]
    }

    private static let kinds: Set<String> = [
        "FUNCTION", "PROCEDURE", "PROC", "TRIGGER", "VIEW", "EVENT", "TABLE", "INDEX", "TYPE", "SEQUENCE", "SCHEMA", "DATABASE",
    ]
    /// What can stand before the kind without being one.
    private static let modifiers: Set<String> = [
        "OR", "REPLACE", "ALTER", "TEMP", "TEMPORARY", "GLOBAL", "LOCAL", "UNLOGGED", "UNIQUE", "FULLTEXT", "SPATIAL",
        "CLUSTERED", "NONCLUSTERED", "COLUMNSTORE", "PRIMARY", "XML", "MATERIALIZED", "RECURSIVE", "CONSTRAINT",
        "VIRTUAL", "FOREIGN", "EXTERNAL", "AGGREGATE",
    ]
}
