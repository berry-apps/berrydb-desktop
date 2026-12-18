import BerryCore
import BerryDriverKit

/// Decides whether a statement the assistant proposes may run without an
/// approval card. SQL is proven by `SQLReadProof`, shared with every other
/// path that runs a statement again without review; the Mongo shell check
/// stays here because only the assistant runs shell scripts.
enum ReadOnlyStatement {
    // MARK: - SQL

    static func isReadOnlySQL(_ sql: String, driver: DriverID?) -> Bool {
        SQLReadProof.isPortablyReadOnly(sql, driver: driver)
    }

    /// Scalar reads made while lexing `sql`; see `SQLReadProof.lexingSteps`.
    static func sqlLexingSteps(_ sql: String) -> Int {
        SQLReadProof.lexingSteps(sql)
    }

    // MARK: - Mongo shell

    /// Methods the shell resolver turns into a query, never a write.
    static let mongoReadMethods: Set<String> = [
        "find", "findOne", "aggregate", "countDocuments", "estimatedDocumentCount", "distinct",
    ]
    /// Cursor modifiers the resolver accepts after `find`.
    static let mongoCursorMethods: Set<String> = ["sort", "limit"]
    /// Pipeline stages that write their output to a collection
    /// (https://www.mongodb.com/docs/manual/reference/operator/aggregation/out/,
    /// https://www.mongodb.com/docs/manual/reference/operator/aggregation/merge/).
    private static let mongoWritingStages: Set<String> = ["$out", "$merge"]

    /// True for one `db.<collection>.<read method>(...)` call, with cursor
    /// modifiers only after `find` as the resolver allows, that names no
    /// writing pipeline stage.
    /// The method actually called decides, not a substring anywhere in the
    /// text. Elasticsearch and Qdrant scripts arrive on the same path and
    /// never match, so they always need approval.
    static func isReadOnlyMongoShell(_ text: String) -> Bool {
        guard var tokens = mongoTokens(text) else { return false }
        if tokens.last == .punctuation(";") { tokens.removeLast() }
        guard !tokens.contains(.punctuation(";")), tokens.count > 5,
              tokens[0] == .word("db"), tokens[1] == .punctuation("."), tokens[3] == .punctuation("."),
              case .word = tokens[2], case .word(let method) = tokens[4], mongoReadMethods.contains(method),
              let close = mongoClosingIndex(tokens, open: 5)
        else { return false }
        var index = close + 1
        if index < tokens.count, method != "find" { return false }
        while index < tokens.count {
            guard tokens[index] == .punctuation("."), index + 2 < tokens.count,
                  case .word(let modifier) = tokens[index + 1], mongoCursorMethods.contains(modifier),
                  let modifierClose = mongoClosingIndex(tokens, open: index + 2)
            else { return false }
            index = modifierClose + 1
        }
        return !tokens.contains { token in
            switch token {
            case .word(let value), .string(let value): mongoWritingStages.contains(value.lowercased())
            case .punctuation, .number: false
            }
        }
    }

    private enum MongoToken: Equatable {
        case word(String)
        case string(String)
        case punctuation(Character)
        case number
    }

    /// Tokens as the executor's Mongo shell lexer reads them, Character by
    /// Character, or nil for anything it would reject or read differently.
    /// Comments and backslashes are rejected: the statement splitter that runs
    /// before that lexer skips neither, so a quote or `;` inside a comment
    /// splits the script differently than the lexer reads it.
    private static func mongoTokens(_ text: String) -> [MongoToken]? {
        let characters = Array(text)
        var tokens: [MongoToken] = []
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character.isWhitespace {
                index += 1
                continue
            }
            switch character {
            case "\\", "/":
                return nil
            case "'", "\"":
                guard let close = characters[(index + 1)...].firstIndex(of: character) else { return nil }
                let value = String(characters[(index + 1)..<close])
                // A control character could end a NUL-terminated BSON key
                // early and turn it into a stage name.
                guard !value.unicodeScalars.contains(where: { isEscapeOrControl($0) }) else { return nil }
                tokens.append(.string(value))
                index = close + 1
            case "(", ")", "{", "}", "[", "]", ",", ":", ".", ";":
                tokens.append(.punctuation(character))
                index += 1
            default:
                let start = index
                if character == "-" || character.isNumber {
                    index += 1
                    while index < characters.count, characters[index].isNumber || characters[index] == "." {
                        index += 1
                    }
                    guard Double(String(characters[start..<index])) != nil else { return nil }
                    tokens.append(.number)
                } else if isMongoIdentifierCharacter(character), !character.isNumber {
                    index += 1
                    while index < characters.count, isMongoIdentifierCharacter(characters[index]) { index += 1 }
                    tokens.append(.word(String(characters[start..<index])))
                } else {
                    return nil
                }
            }
        }
        return tokens
    }

    /// What the shell lexer reads as part of an identifier: letters,
    /// numbers, `_` and `$`.
    private static func isMongoIdentifierCharacter(_ character: Character) -> Bool {
        if character.isLetter || character.isNumber { return true }
        return character == "_" || character == "$"
    }

    private static func isEscapeOrControl(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "\\" { return true }
        return scalar.value < 0x20 || scalar.value == 0x7F
    }

    private static func mongoClosingIndex(_ tokens: [MongoToken], open: Int) -> Int? {
        guard tokens[open] == .punctuation("(") else { return nil }
        var depth = 0
        for index in open..<tokens.count {
            switch tokens[index] {
            case .punctuation("("), .punctuation("["), .punctuation("{"):
                depth += 1
            case .punctuation(")"), .punctuation("]"), .punctuation("}"):
                depth -= 1
                if depth == 0 { return index }
            default:
                break
            }
        }
        return nil
    }
}
