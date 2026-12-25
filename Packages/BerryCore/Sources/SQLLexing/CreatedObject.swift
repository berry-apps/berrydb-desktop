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
        // A `DEFINER` or `TEMPORARY` can stand between.
        guard let kindIndex = tokens.indices.prefix(20).first(where: { word($0).map(Self.kinds.contains) ?? false }),
              let kind = word(kindIndex) else { return nil }
        var start = kindIndex + 1
        while let next = word(start), ["IF", "NOT", "EXISTS", "CONCURRENTLY"].contains(next) { start += 1 }
        guard tokens.indices.contains(start) else { return nil }
        var end = start
        // The parts of the name, joined by periods.
        while end + 2 < tokens.count, tokens[end + 1].kind == .punctuation(".") { end += 2 }
        switch tokens[start].kind {
        case .word, .quotedIdentifier: break
        default: return nil
        }
        name = (kind == "PROC" ? "PROCEDURE" : kind) + " " + statement[tokens[start].range.lowerBound..<tokens[end].range.upperBound]
    }

    private static let kinds: Set<String> = [
        "FUNCTION", "PROCEDURE", "PROC", "TRIGGER", "VIEW", "EVENT", "TABLE", "INDEX", "TYPE", "SEQUENCE", "SCHEMA", "DATABASE",
    ]
}
