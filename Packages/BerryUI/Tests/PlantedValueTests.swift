import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// Statements and errors of every engine with values put into them at random,
/// and the whole text that would be sent about each. `ValueMaskTests` tries
/// the ways to write a value one at a time. Here the parts of an error quote
/// what stands in the statement, and half of the statements are damaged.
///
/// A failure prints its seed. With `firstSeed` set to that and `cases` to 1
/// it is the only one that runs.
@Suite("Values planted in a question about an error", .timeLimit(.minutes(5)))
struct PlantedValueTests {
    private static let firstSeed: UInt64 = 374_000, cases = 100

    // MARK: What is planted

    /// Keywords and names of the schema that are values as well. Without
    /// quotes they are known for one only in a row.
    private static let known = ["Max", "Long", "Order", "Day", "email", "Users", "Active"]
    /// `?` is a value anywhere and `§` one in a row, which can lack its quotes.
    private static let statements = [
        "INSERT INTO people (id, name) VALUES (5, §), (6, §)", "INSERT INTO people VALEUS (§, 5)", "INSERT INTO people (5, §)",
        "UPDATE people SET name = ? WHERE id = 5 AND city = ?", "SELCT id, name FORM people WEHRE name = ? OR city IN (?, ?)",
        "SELECT CASE WHEN name = ? THEN ? END FROM people WHERE name LIKE ?", "DELETE FROM people WHERE name = ?; INSERT INTO users VALUES (§)",
        "WITH x AS (SELECT ? AS y) SELECT * FROM x JOIN people ON people.name = ?", "CREATE TABLE archive (id int DEFAULT 5, name text DEFAULT ?)",
        "CALL archive(5, ?)",
    ]
    private static func ownStatements(of driver: DriverID) -> [String] {
        switch driver {
        case .postgres: [
            "COPY people FROM stdin;\n5\t§\n6\t§", "INSERT INTO people (id) VALUES (§) ON CONFLICT (id) DO UPDATE SET name = ?",
            "SELECT * FROM (VALUES (5, §)) x WHERE name = ?::text",
        ]
        case .mysql: ["INSERT INTO people (id) VALUES (§) ON DUPLICATE KEY UPDATE name = ?", "REPLACE INTO people VALUES ROW(5, §)"]
        case .sqlserver: [
            "SELECT TOP 5 * FROM people WHERE name = ? INSERT people (5, §)", "EXEC archive ?, 5",
            "MERGE people USING users ON 1 = 1 WHEN NOT MATCHED THEN INSERT (id) VALUES (§);",
        ]
        case .sqlite, .libsql: ["INSERT OR REPLACE INTO people VALUES (§)"]
        case .dynamodb: ["INSERT INTO people VALUE {'id': ?, 'name': ?}", "SELECT * FROM people WHERE name = ? AND contains(city, ?)"]
        case .mongodb: [
            "db.people.find({ name: ?, age: { $gt: ? } })", "db.people.insertMany([{ name: ? }, { city: [?, ?] }])",
            "db.people.fnd({ name: ? }", "db.people.updateOne({ id: 5 }, { $set: { name: ? } })",
        ]
        case .qdrant: [
            #"{"op": "search", "collection": "people", "filter": {"must": [{"key": "name", "match": {"value": ?}}]}, "limit": 5}"#,
            #"{"op": "upsert", "points": [{"id": 5, "payload": {"name": ?, "city": [?, ?]}}]}"#,
        ]
        case .elasticsearch: [
            #"{"index": "people", "query": {"term": {"name": ?}}, "size": 5}"#, #"{"index": "people", "query": {"terms": {"name": [?, ?]}}"#,
        ]
        case .redis: []
        }
    }
    /// How somebody writes a value `~` who forgets the quotes or takes others.
    private static let forms = [
        "~", "'~", "~'", "'~'", "\"~\"", "`~`", "[~]", "-- ~\n", "/* ~ */", "'O'~'", "$$~$$", "N'~'", "@~", "~@~", "0x12~", "# ~\n", "// ~\n", "{ ~: 5 }",
    ]
    private static let messages = [
        "invalid input syntax for type integer: \"?\"", "Duplicate entry '?' for key 'people.name'", "near \"?\": syntax error",
        "Conversion failed when converting the varchar value '?' to data type int.", "Data too long for column 'name' at row 1",
        "You have an error in your SQL syntax; check the manual that corresponds to your MySQL server version for the right syntax to use near '?' at line 1",
        "E11000 duplicate key error collection: shop.people index: name_1 dup key: { name: \"?\" }",
        "failed to parse field [age] of type [integer]. Preview of field's value: '?'", "The duplicate key value is (5, ?).",
        "Format error in JSON body: unknown variant `?`, expected one of `match`, `range`", "ungültige Eingabesyntax für Typ integer: »?«",
    ]
    private static let details = ["Key (name)=(?) already exists.", "Failing row contains (5, ?, null)."]
    private static let contexts = ["COPY people, line 1, column name: \"?\"", "unnamed portal parameter $1 = '?'"]
    private static let queries = ["SELECT id FROM people WHERE name = ?", "INSERT INTO users VALUES (5, '?')"]

    // MARK: One case

    private struct Example {
        /// The statement, message, detail, hint, context, the statement of a
        /// function and the word the server stopped at.
        var parts: [String]
        /// Every invented word and number in them.
        var invented: [String] = []
        /// The known word that can stand in the place of an invented one.
        var known: [String: String] = [:]

        func withKnownWords() -> [String] {
            var changed = parts
            for (word, other) in known {
                changed = changed.map { $0.replacingOccurrences(of: word, with: other) }
            }
            return changed
        }
    }

    private static func pick(_ texts: [String], _ numbers: inout SeededGenerator) -> String { texts.randomElement(using: &numbers)! }

    /// One to three words that are close to no word of a language.
    private static func inventWords(_ numbers: inout SeededGenerator) -> [String] {
        let letters = Array("bcdfghjklmnrtvwx"), count = Int.random(in: 1...3, using: &numbers)
        var words: [String] = []
        for _ in 0..<count {
            var word = "Zq"
            for _ in 0..<4 { word.append(letters.randomElement(using: &numbers)!) }
            words.append(word)
        }
        return words
    }

    private static func joined(_ words: [String], _ numbers: inout SeededGenerator) -> String {
        var text = words[0]
        for word in words.dropFirst() { text += pick([" ", " ", "-", ", ", "'s "], &numbers) + word }
        return text
    }

    /// As it is right in the language of `driver`.
    private static func literal(_ text: String, _ driver: DriverID, _ numbers: inout SeededGenerator) -> String {
        let escaped = "'" + text.replacingOccurrences(of: "'", with: "''") + "'", quoted = "\"" + text + "\""
        switch driver {
        case .qdrant, .elasticsearch: return quoted
        case .mongodb: return pick([quoted, "'" + text.replacingOccurrences(of: "'", with: "\\'") + "'"], &numbers)
        case .postgres: return pick([escaped, "$$" + text + "$$"], &numbers)
        case .mysql: return pick([escaped, quoted], &numbers)
        default: return escaped
        }
    }

    /// Either every value is a known word, written right, or every one is
    /// invented, written in any way and in a statement that can be damaged.
    private static func makeExample(_ driver: DriverID, _ numbers: inout SeededGenerator) -> Example {
        let isLoose = Bool.random(using: &numbers)
        var templates = ownStatements(of: driver)
        if !isDocument(driver) { templates += statements }
        var statement = pick(templates, &numbers)
        var example = Example(parts: []), contents: [String] = []
        while let place = statement.firstIndex(where: { $0 == "?" || $0 == "§" }) {
            let isInRow = statement[place] == "§", words = inventWords(&numbers)
            var text = joined(words, &numbers), written = text
            if isLoose, Int.random(in: 0..<5, using: &numbers) == 0 {
                text = String(Int.random(in: 100_000...999_999_999, using: &numbers))
                (written, example.invented) = (text, example.invented + [text])
            } else {
                example.invented += words
                if isLoose {
                    written = pick(forms, &numbers).replacingOccurrences(of: "~", with: text)
                } else {
                    for word in words { example.known[word] = pick(known, &numbers) }
                    let isBare = isInRow && !text.contains("'") && Bool.random(using: &numbers)
                    if !isBare { written = literal(text, driver, &numbers) }
                }
            }
            contents.append(text)
            statement.replaceSubrange(place...place, with: written)
        }
        var pieces = statement.components(separatedBy: " ")
        if isLoose, Bool.random(using: &numbers) {
            let one = pieces.indices.randomElement(using: &numbers)!, other = pieces.indices.randomElement(using: &numbers)!
            switch Int.random(in: 0..<3, using: &numbers) {
            case 0: pieces.remove(at: one)
            case 1: pieces.insert(pieces[one], at: other)
            default: pieces.swapAt(one, other)
            }
            statement = pieces.joined(separator: " ")
        }

        let marked = pick(pieces, &numbers)
        /// With a value of the statement or one that only the server knows.
        func filled(_ templates: [String]) -> String {
            let own = inventWords(&numbers), other = joined(own, &numbers)
            example.invented += own
            return pick(templates, &numbers).replacingOccurrences(of: "?", with: pick(contents + [other], &numbers))
        }
        // Without marks around it a known word is one of the server's.
        let bareMessages = ["no such column: ?", "The value ? is wrong"]
        let message = filled(isLoose ? messages + bareMessages : messages)
        let detail = filled(details), hint = filled(["Perhaps you meant \"?\"."]), context = filled(contexts), query = filled(queries)
        example.parts = [statement, message, detail, hint, context, query, marked]
        return example
    }

    // MARK: What is sent of it

    private static func isDocument(_ driver: DriverID) -> Bool { [.mongodb, .qdrant, .elasticsearch].contains(driver) }

    /// The labels, defaults and conditions of a table are values as well.
    private static let table = TableDetail(
        ref: TableRef(name: "people"),
        columns: ["id", "name", "email", "city", "active"].map {
            ColumnInfo(name: $0, declaredType: "enum('Zqlabel')", isNullable: true, defaultValue: "'Zqlabel'", isPrimaryKey: false)
        },
        indexes: [IndexInfo(name: "people_name", isUnique: true, columns: ["(name = 'Zqlabel')"])], foreignKeys: []
    )

    private func sent(_ parts: [String], _ driver: DriverID, _ kind: ErrorQuestion.Kind) async -> String? {
        var fields = ServerErrorFields()
        fields.sqlState = "42601"
        (fields.detail, fields.hint, fields.context, fields.internalQuery) = (parts[2], parts[3], parts[4], parts[5])
        let language: ValueMask.Language = Self.isDocument(driver) ? .script : .sql(driver)
        let failure = QueryFailure(DriverError.queryFailed(message: parts[1], code: nil, fields: fields))
        let question = ErrorQuestion(
            statement: parts[0], language: language, engine: driver.rawValue, failure: failure, marked: parts[6],
            tables: [Self.table], names: ["people", "users"], otherNames: ["shop"], answersIn: "en"
        )
        return await question.content(kind)?.text
    }

    private static func count(_ text: String) -> [String: Int] {
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "_" }
        return words.reduce(into: [:]) { $0[String($1), default: 0] += 1 }
    }

    /// Redis has no statements that can be explained.
    @Test(arguments: DriverID.allCases.filter { $0 != .redis })
    func noPlantedValueIsSent(driver: DriverID) async throws {
        var read = 0
        for number in 0..<Self.cases {
            let seed = Self.firstSeed + UInt64(number), kind: ErrorQuestion.Kind = seed % 2 == 0 ? .explain : .fix
            var numbers = SeededGenerator(state: seed)
            let example = Self.makeExample(driver, &numbers)
            guard let text = await sent(example.parts, driver, kind) else { continue }
            if text.contains("Statement:\n") { read += 1 }
            let lowered = text.lowercased()
            for word in example.invented + ["Zqlabel"] where lowered.contains(word.lowercased()) {
                Issue.record("seed \(seed), \(driver): \(word) of \(example.parts)\n\(text)")
            }

            // The same question with the known words. One of them can be in
            // the statement and in the text around it, but not more often.
            guard !example.known.isEmpty, let other = await sent(example.withKnownWords(), driver, kind) else { continue }
            let before = Self.count(text), after = Self.count(other)
            for word in Set(example.known.values.map { $0.lowercased() }) where after[word, default: 0] > before[word, default: 0] {
                Issue.record("seed \(seed), \(driver): \(word) of \(example.withKnownWords())\n\(other)")
            }
        }
        // Most of the statements can be read, so this is no test of a refusal.
        #expect(read * 3 > Self.cases * 2, "\(read) of \(Self.cases)")
    }
}
