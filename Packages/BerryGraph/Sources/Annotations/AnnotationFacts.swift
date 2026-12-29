import BerryDriverKit
import BerryStore
import Foundation

/// What a name was confirmed against. Nil for what was not known.
///
/// The keys, and how the marks are made, stand in the store and in files. A
/// fact that is taken in another way needs a key of its own, or everything
/// that was confirmed would look changed.
public struct AnnotationFacts: Codable, Sendable, Equatable {
    public enum Fact: Sendable, Hashable { case type, primaryKey, query, comment, evidence }

    /// Of a column.
    public var type: String?
    /// The columns of the primary key of a table, sorted: their order says
    /// nothing about what the table is.
    public var primaryKey: [String]?
    /// A `ContentHash` of the query of a view.
    public var query: String?
    /// The release that wrote the query, such as `16` or `8.4`. Nil where a
    /// server keeps the text as it was typed. The queries of two releases are
    /// not compared.
    public var queryVersion: String?
    /// A `ContentHash` of the comment in the database, also of the empty one.
    public var comment: String?
    /// A `ContentHash` of `Finding.mark`.
    public var evidence: String?
    /// How much of its limit a number had used that rises until work stops, see
    /// `Finding.usedPercent`. That it is higher now is no change by itself.
    public var usedPercent: Int?

    public init(
        type: String? = nil, primaryKey: [String]? = nil, query: String? = nil, queryVersion: String? = nil, comment: String? = nil,
        evidence: String? = nil, usedPercent: Int? = nil
    ) {
        self.type = type
        self.primaryKey = primaryKey?.sorted()
        self.query = query
        self.queryVersion = queryVersion
        self.comment = comment
        self.evidence = evidence
        self.usedPercent = usedPercent
    }

    enum CodingKeys: String, CodingKey {
        case type, query, comment, evidence
        case primaryKey = "primary_key", queryVersion = "query_version", usedPercent = "used_percent"
    }

    public init(_ object: SchemaSnapshot.Object, column: String?, on engine: SchemaSnapshot.Engine) {
        guard let column else {
            let isView = object.key.kind == SchemaObjectKind.view.rawValue
            self.init(primaryKey: isView ? nil : object.definition?.columns.filter(\.primaryKey).map(\.name), rules: object.rules, on: engine)
            return
        }
        let type = object.definition?.columns.first { $0.name == column }?.type
        // The history of SQL Server can have a type without its length.
        let isWhole = !object.unrecorded.contains("type_length") || type.map(RecordedSchemaReader.isWholeType) == true
        self.init(
            type: isWhole ? type : nil, of: column, isListed: type != nil,
            rules: object.unrecorded.contains("columns") ? nil : object.rules
        )
    }

    /// - Parameter rules: read inside `withCatalogReads`, as the stored schema
    ///   is. Elsewhere PostgreSQL leaves out the schemas that the search path
    ///   finds, and the query of a view then looks like another one.
    public init(_ detail: TableDetail, _ rules: TableRules?, column: String?, on engine: SchemaSnapshot.Engine) {
        guard let column else {
            let isView = rules?.viewText != nil || rules?.unknown?.contains("view_text") == true
            self.init(primaryKey: isView ? nil : detail.columns.filter(\.isPrimaryKey).map(\.name), rules: rules, on: engine)
            return
        }
        let listed = detail.columns.first { $0.name == column }
        self.init(type: listed.map { $0.exactType ?? $0.declaredType }, of: column, isListed: listed != nil, rules: rules)
    }

    /// What an answer to `finding` is given for. A definition can have a
    /// password in it, so a mark of it is kept, as of a comment.
    ///
    /// `SchemaAnnotations.confirm` takes these facts by place, and two findings
    /// can have one place, so answer one check in each call.
    public init(_ finding: Finding) {
        self.init(evidence: finding.mark.map { ContentHash.fnv1a64(Self.withoutPasswords($0)) }, usedPercent: finding.usedPercent)
    }

    /// What a person decides about a relationship of `columns`. The type of
    /// one column is kept. Several have none in common, and a comment does not
    /// say what a column refers to.
    public init(relationshipOf columns: [String], in object: SchemaSnapshot.Object, on engine: SchemaSnapshot.Engine) {
        self.init(type: columns.count == 1 ? AnnotationFacts(object, column: columns[0], on: engine).type : nil)
    }

    private init(primaryKey: [String]?, rules: TableRules?, on engine: SchemaSnapshot.Engine) {
        self.init(primaryKey: primaryKey, comment: rules?.comment.map { Self.mark(ofComment: $0) })
        guard let text = rules?.viewText else { return }
        // SQL Server and SQLite keep a view as it was typed. The others write
        // it anew: PostgreSQL 14.25 has `SELECT t.id FROM t` for what is
        // `SELECT id FROM t` on 16.16.
        let writesViews = engine != .sqlserver && engine != .sqlite
        let release = writesViews ? rules?.viewRelease : nil
        guard release != nil || !writesViews else { return }
        (query, queryVersion) = (Self.mark(ofQuery: text), release)
    }

    private init(type: String?, of column: String, isListed: Bool, rules: TableRules?) {
        self.init(type: type)
        guard let rules, rules.unknown?.contains("columns") != true else { return }
        // A column that the rules leave out has nothing to tell.
        let own = rules.columns.first { $0.name == column }
        guard isListed || own != nil, own?.unknown?.contains("comment") != true else { return }
        comment = Self.mark(ofComment: own?.comment ?? "")
    }

    /// Nil when nothing is known on both sides.
    ///
    /// - Parameter engine: whose types they are.
    public func changed(since seen: AnnotationFacts, engine: SchemaSnapshot.Engine) -> Set<Fact>? {
        var changed: Set<Fact> = []
        var isCompared = false
        func compare<Value>(_ now: Value?, _ then: Value?, _ fact: Fact, by isSame: (Value, Value) -> Bool) {
            guard let now, let then else { return }
            isCompared = true
            if !isSame(now, then) { changed.insert(fact) }
        }
        compare(type, seen.type, .type, by: engine.isSameType)
        compare(primaryKey, seen.primaryKey, .primaryKey, by: ==)
        if queryVersion == seen.queryVersion { compare(query, seen.query, .query, by: ==) }
        compare(comment, seen.comment, .comment, by: ==)
        compare(evidence, seen.evidence, .evidence, by: ==)
        return isCompared ? changed : nil
    }

    // MARK: Marks

    /// The stored schema has its passwords masked and a server has not, so
    /// both are taken without. A short password could also be found from a
    /// mark of it.
    static func mark(ofComment text: String) -> String { ContentHash.fnv1a64(withoutPasswords(text)) }

    /// The head of the statement of a view says how it was typed.
    private static func mark(ofQuery text: String) -> String {
        let query = TableRules(viewText: text).withoutPasswords().viewText ?? ""
        return ContentHash.fnv1a64(ViewStatement(query)?.text(head: "") ?? query)
    }

    /// Plain words that can also quote SQL, as in a comment of the database.
    static func withoutPasswords(_ text: String) -> String {
        var column = TableRules.Column(name: "")
        column.comment = text
        return TableRules(columns: [column]).withoutPasswords().columns.first?.comment ?? ""
    }

    /// Whether `schema` stands in front of a name in `type`, in whatever case:
    /// a type that is not compared does no harm.
    static func names(_ schema: String, in type: String) -> Bool {
        let tokens = CatalogToken.all(in: type)
        return tokens.indices.dropLast().contains { place in
            tokens[place + 1].text == "." && tokens[place].name.compare(schema, options: .caseInsensitive) == .orderedSame
        }
    }

    private static func isMark(_ text: String) -> Bool {
        text.utf8.count == 16 && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    private static func isRelease(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 16 && text.utf8.allSatisfy { (0x30...0x39).contains($0) || $0 == 0x2E }
    }

    // MARK: JSON

    var json: [String: JSONValue] {
        var json: [String: JSONValue] = [:]
        json[CodingKeys.type.rawValue] = type.map(JSONValue.string)
        json[CodingKeys.primaryKey.rawValue] = primaryKey.map { JSONValue.array($0.map(JSONValue.string)) }
        json[CodingKeys.query.rawValue] = query.map(JSONValue.string)
        json[CodingKeys.queryVersion.rawValue] = queryVersion.map(JSONValue.string)
        json[CodingKeys.comment.rawValue] = comment.map(JSONValue.string)
        json[CodingKeys.evidence.rawValue] = evidence.map(JSONValue.string)
        json[CodingKeys.usedPercent.rawValue] = usedPercent.map { JSONValue.number(Decimal($0)) }
        return json
    }

    /// The facts this version understands, nil for none, and the others as
    /// they are. A fact in another form is one of the others: it is not known,
    /// which is not the same as changed.
    static func read(_ json: [String: JSONValue]) -> (facts: AnnotationFacts?, others: [String: JSONValue]) {
        var facts = AnnotationFacts()
        var others: [String: JSONValue] = [:]
        for (key, value) in json {
            switch (CodingKeys(rawValue: key), value) {
            case (.type?, .string(let text)): facts.type = text
            case (.query?, .string(let text)) where isMark(text): facts.query = text
            case (.queryVersion?, .string(let text)) where isRelease(text): facts.queryVersion = text
            case (.comment?, .string(let text)) where isMark(text): facts.comment = text
            case (.evidence?, .string(let text)) where isMark(text): facts.evidence = text
            case (.usedPercent?, .number(let number)):
                if let percent = (0...100).first(where: { Decimal($0) == number }) { facts.usedPercent = percent } else { others[key] = value }
            case (.primaryKey?, .array(let values)):
                let names = values.compactMap { value -> String? in
                    guard case .string(let name) = value else { return nil }
                    return name
                }
                if names.count == values.count { facts.primaryKey = names.sorted() } else { others[key] = value }
            default: others[key] = value
            }
        }
        return (facts == AnnotationFacts() ? nil : facts, others)
    }
}
