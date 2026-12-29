import BerryDriverKit

/// One part of what an entry is about.
enum NamePart {
    /// A schema, a table or a view, or the database.
    case object(String?)
    case column(String?)
    /// A kind or a field, whose case always counts.
    case word(String)
}

/// How the names of one database are compared.
struct NameRule: Sendable {
    let engine: SchemaSnapshot.Engine
    /// Of columns.
    let takesCasesForOne: Bool
    /// Of schemas and tables.
    let takesTableCasesForOne: Bool

    /// - Parameter takesTableCasesForOne: nil for the rule of the engine. MySQL
    ///   and MariaDB can keep `Orders` and `orders` as two tables, by a setting
    ///   of the server, so there the case of a table counts
    ///   (https://dev.mysql.com/doc/refman/8.4/en/identifier-case-sensitivity.html).
    ///   Pass true only where it is seen which tables there are.
    init(engine: SchemaSnapshot.Engine, takesCasesForOne: Bool, takesTableCasesForOne: Bool? = nil) {
        self.engine = engine
        self.takesCasesForOne = takesCasesForOne
        self.takesTableCasesForOne = takesTableCasesForOne ?? (takesCasesForOne && !engine.schemaIsDatabase)
    }

    /// By the characters: `String` takes two normalization forms of a word for
    /// one, and PostgreSQL and SQLite keep them as two names.
    func folded(_ part: NamePart) -> String {
        switch part {
        case .object(let name): text(name, isFolded: takesTableCasesForOne)
        case .column(let name): text(name, isFolded: takesCasesForOne)
        case .word(let word): text(word, isFolded: false)
        }
    }

    func folded(_ parts: [NamePart]) -> String { parts.map { folded($0) }.joined(separator: TableRef.separator) }

    private func text(_ name: String?, isFolded: Bool) -> String {
        let name = name ?? ""
        return (isFolded ? engine.folded(name) : name).spelledOut
    }

    func isSame(_ one: NamePart, _ other: NamePart) -> Bool { folded(one) == folded(other) }
}

extension PlaceIndex: Sendable where Value: Sendable {}

/// Finds a value by names. The names as they are written come first. Then the
/// only value is found that has the same names by the rule: two that differ
/// in case can both have been written before the rule was known.
struct PlaceIndex<Value> {
    private let rule: NameRule
    private var exact: [String: Value] = [:]
    private var folded: [String: [Value]] = [:]

    init(_ rule: NameRule) { self.rule = rule }

    /// The first value of a place stays.
    mutating func insert(_ value: Value, at parts: [NamePart]) {
        let key = Self.key(parts)
        guard exact[key] == nil else { return }
        exact[key] = value
        folded[rule.folded(parts), default: []].append(value)
    }

    func exactly(_ parts: [NamePart]) -> Value? { exact[Self.key(parts)] }

    subscript(_ parts: [NamePart]) -> Value? {
        if let value = exactly(parts) { return value }
        guard let all = folded[rule.folded(parts)], all.count == 1 else { return nil }
        return all[0]
    }

    static func key(_ parts: [NamePart]) -> String {
        parts.map { part in
            switch part {
            case .object(let name), .column(let name): (name ?? "").spelledOut
            case .word(let word): word.spelledOut
            }
        }.joined(separator: TableRef.separator)
    }
}
