import Foundation

/// Compares the type and the default of a column as a statement writes them
/// with what the server gives for them. Two texts that differ here can still
/// mean the same, so only equal ones tell something.
public enum DefinitionText {
    /// Whether both name one type: `varchar(20)` is
    /// `character varying(20)`.
    public static func isSameType(_ one: String, _ other: String) -> Bool { typeParts(one) == typeParts(other) }

    /// Whether both are one value: `'new'` is `'new'::text`, and `0` is
    /// `((0))`.
    public static func isSameValue(_ one: String, _ other: String) -> Bool {
        let (first, second) = (value(one), value(other))
        if first.text == second.text { return true }
        return !first.isQuoted && !second.isQuoted && folded(first.text) == folded(second.text)
    }

    /// Whether the text takes a default away.
    public static func isNoValue(_ text: String) -> Bool {
        let written = value(text)
        return !written.isQuoted && ["", "null"].contains(folded(written.text))
    }

    private static let synonyms = [
        "int": "integer", "int4": "integer", "int8": "bigint", "int2": "smallint", "bool": "boolean",
        "varchar": "character varying", "char varying": "character varying", "char": "character", "decimal": "numeric", "dec": "numeric",
        "float8": "double precision", "float4": "real", "timestamp": "timestamp without time zone",
        "timestamptz": "timestamp with time zone", "time": "time without time zone", "timetz": "time with time zone",
        "varbit": "bit varying",
    ]

    private static func typeParts(_ text: String) -> [String] {
        let plain = text.replacingOccurrences(of: #"\[([A-Za-z_]\w*)\]"#, with: "$1", options: .regularExpression)
        var name = folded(plain)
        var length = ""
        if let start = name.firstIndex(of: "("), let end = name.lastIndex(of: ")"), start < end {
            length = String(name[start...end])
            name.removeSubrange(start...end)
        }
        var dimensions = ""
        while name.hasSuffix("[]") {
            name.removeLast(2)
            dimensions += "[]"
        }
        name = name.split(separator: " ").joined(separator: " ")
        return [synonyms[name] ?? name, length, dimensions]
    }

    /// In lower case outside quotes, with one space between words and none
    /// beside a sign.
    private static func folded(_ text: String) -> String {
        var result = ""
        var quote: Character?
        for character in text {
            if let open = quote {
                result.append(character)
                if character == open { quote = nil }
            } else if character.isWhitespace {
                if let last = result.last, last != " ", !"(,".contains(last) { result.append(" ") }
            } else {
                if "(),".contains(character), result.last == " " { result.removeLast() }
                if "'\"".contains(character) { quote = character }
                result += character.lowercased()
            }
        }
        return result.last == " " ? String(result.dropLast()) : result
    }

    /// Without the parentheses around it, the cast behind it and its quotes.
    private static func value(_ text: String) -> (text: String, isQuoted: Bool) {
        var characters = Array(text.trimmingCharacters(in: .whitespacesAndNewlines))
        while let inside = unwrapped(characters) { characters = inside }
        if let cast = places(of: ":", in: characters).first(where: { characters.indices.contains($0 + 1) && characters[$0 + 1] == ":" }) {
            characters = Array(String(characters[..<cast]).trimmingCharacters(in: .whitespaces))
            while let inside = unwrapped(characters) { characters = inside }
        }
        var literal = characters[...]
        if literal.first == "N" || literal.first == "n", literal.dropFirst().first == "'" { literal = literal.dropFirst() }
        guard literal.count > 1, literal.first == "'", literal.last == "'" else { return (String(characters), false) }
        let inside = String(literal.dropFirst().dropLast())
        // Two literals with something between them are no literal.
        guard !inside.replacingOccurrences(of: "''", with: "").contains("'") else { return (String(characters), false) }
        return (inside.replacingOccurrences(of: "''", with: "'"), true)
    }

    /// What stands in the parentheses that hold all of it.
    private static func unwrapped(_ characters: [Character]) -> [Character]? {
        guard characters.count > 1, characters.first == "(", characters.last == ")" else { return nil }
        let opened = places(of: "(", in: characters)
        let closed = Set(places(of: ")", in: characters))
        guard closed.contains(characters.count - 1) else { return nil }
        var depth = 0
        for place in (opened + closed).sorted() {
            depth += closed.contains(place) ? -1 : 1
            if depth == 0 { return place == characters.count - 1 ? Array(characters.dropFirst().dropLast()) : nil }
        }
        return nil
    }

    /// Where a sign stands outside quotes.
    private static func places(of sign: Character, in characters: [Character]) -> [Int] {
        var places: [Int] = []
        var isQuoted = false
        for (place, character) in characters.enumerated() {
            if character == "'" { isQuoted.toggle() } else if character == sign, !isQuoted { places.append(place) }
        }
        return places
    }
}
