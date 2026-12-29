import BerryDriverKit
import BerryStore
import Foundation

/// One text that a person or a rule gave a table, a view or a column, such as
/// its display name, and how far it can be relied on.
public struct SchemaAnnotation: Sendable, Equatable {
    public struct Place: Sendable, Hashable {
        public let object: SchemaObjectKey
        /// Nil for the table or view itself.
        public let column: String?

        public init(object: SchemaObjectKey, column: String? = nil) {
            self.object = object
            self.column = column
        }
    }

    // These are open texts: a value of a later version is kept as it is. The
    // raw values stand in the store and in files, so they never change.

    public struct Field: RawRepresentable, Sendable, Hashable {
        public static let displayName = Field(rawValue: "display_name")
        public static let description = Field(rawValue: "description")

        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        /// The most Unicode code points a value can have.
        public var longest: Int { self == .displayName ? 200 : 10_000 }
    }

    public struct State: RawRepresentable, Sendable, Hashable {
        public static let suggested = State(rawValue: "suggested")
        public static let confirmed = State(rawValue: "confirmed")

        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
    }

    public struct Source: RawRepresentable, Sendable, Hashable {
        public static let person = Source(rawValue: "person")
        public static let rule = Source(rawValue: "rule")
        public static let assistant = Source(rawValue: "assistant")

        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
    }

    public let place: Place
    public let field: Field
    public var value: String
    public var state: State
    public var source: Source
    /// As the person or the file gave it. It proves nothing.
    public var author: String?
    public var changedAt: Date
    /// What the value was confirmed against.
    public var seen: AnnotationFacts?
    /// Keys and facts of a later version, as JSON. They go from the file to
    /// the store and back as they came.
    public var more: String?
    /// Whether it was written while the connection led to another server or
    /// file. True only of an entry that was read from the store and says where
    /// it was written. It is about the connection and not about the text, so
    /// neither a file nor `==` has it.
    public var isFromElsewhere: Bool { origin.isElsewhere }
    private var origin = Origin()

    private struct Origin: Sendable, Equatable {
        var isElsewhere = false
        static func == (_: Origin, _: Origin) -> Bool { true }
    }

    public init(
        place: Place, field: Field, value: String, state: State, source: Source, author: String? = nil, changedAt: Date,
        seen: AnnotationFacts? = nil, more: String? = nil
    ) {
        self.place = place
        self.field = field
        self.value = value
        self.state = state
        self.source = source
        self.author = author
        self.changedAt = changedAt
        self.seen = seen
        self.more = more
    }
}

extension SchemaAnnotation {
    /// The key of what was seen, in a file and in `more`.
    static let seenKey = "seen"

    var parts: [NamePart] { place.parts + [.word(field.rawValue)] }

    /// Also what a later version saw, which belongs to one confirmation.
    mutating func forgetSeen() {
        seen = nil
        var others = JSONValue.object(in: more)
        others[Self.seenKey] = nil
        more = JSONValue.text(of: others)
    }

    /// What a later version added belongs to the value: who checked one text
    /// says nothing about another. So it is kept where the value stays the
    /// same, and `other` adds what this one does not have. What was seen
    /// belongs to one confirmation and is not taken over.
    mutating func keepUnknownKeys(of other: SchemaAnnotation) {
        guard other.value == value, other.more != nil else { return }
        var both = JSONValue.object(in: other.more)
        both[Self.seenKey] = nil
        both.merge(JSONValue.object(in: more)) { $1 }
        let text = JSONValue.text(of: both)
        if Self.size(more: text, seen: seen) <= Self.largestMore { more = text }
    }

    /// Of what is not known, in bytes, and of what was seen. The type of a
    /// MySQL column lists every value of an ENUM
    /// (https://dev.mysql.com/doc/refman/8.4/en/enum.html).
    static let largestMore = 100_000

    static func size(more: String?, seen: AnnotationFacts?) -> Int {
        (more?.utf8.count ?? 0) + (seen.flatMap { JSONValue.text(of: $0.json) }?.utf8.count ?? 0)
    }

    /// A mark of a query and a type can name the schema, so after it got
    /// another name here they cannot be compared.
    mutating func forgetSchema(_ schema: String?) {
        seen?.query = nil
        seen?.queryVersion = nil
        if let schema, let type = seen?.type, AnnotationFacts.names(schema, in: type) { seen?.type = nil }
        if seen == AnnotationFacts() { seen = nil }
    }

    func moved(to place: Place) -> SchemaAnnotation {
        var moved = SchemaAnnotation(
            place: place, field: field, value: value, state: state, source: source, author: author, changedAt: changedAt, seen: seen,
            more: more
        )
        moved.origin = origin
        return moved
    }

    /// - Parameter place: where the connection leads now, as the store writes
    ///   it. Nil when that is not known.
    init(_ record: SchemaAnnotationRecord, now place: String? = nil) {
        // A later version knows more facts and keeps them with the others.
        let (seen, others) = AnnotationFacts.read(JSONValue.object(in: record.seenJSON, level: 4))
        var more = JSONValue.object(in: record.moreJSON)
        if !others.isEmpty {
            more[Self.seenKey] = .object((more[Self.seenKey]?.object ?? [:]).merging(others) { $1 })
        }
        self.init(
            place: record.subject, field: Field(rawValue: record.field), value: record.value, state: State(rawValue: record.state),
            source: Source(rawValue: record.source), author: record.author, changedAt: record.changedAt, seen: seen,
            more: JSONValue.text(of: more)
        )
        // One that does not say where it was written says nothing.
        origin.isElsewhere = record.place != nil && place != nil && record.place != place
    }

    /// A new record, without an ID.
    func record(of profileID: UUID) -> SchemaAnnotationRecord {
        var record = SchemaAnnotationRecord(
            profileID: profileID, database: place.object.database, name: place.object.name, kind: place.object.kind, column: place.column,
            field: field.rawValue, value: value, state: state.rawValue, source: source.rawValue, changedAt: changedAt
        )
        record.take(self)
        return record
    }
}

extension SchemaAnnotation.Place {
    /// False for something that only a later version can look up. Nobody can
    /// say here that it is gone, so its entries are kept and not offered to be
    /// moved or deleted.
    package var isOfKnownKind: Bool { [SchemaObjectKind.table, .view].contains { $0.rawValue == object.kind } }

    var parts: [NamePart] { object.parts + [.column(column)] }
}

extension SchemaObjectKey {
    var parts: [NamePart] { [.object(database), .object(name), .word(kind)] }
}

extension SchemaAnnotationRecord {
    /// What the entry is about. `place` is where the connection led.
    var subject: SchemaAnnotation.Place {
        get { SchemaAnnotation.Place(object: SchemaObjectKey(database: database, name: name, kind: kind), column: column) }
        set {
            database = newValue.object.database
            name = newValue.object.name
            kind = newValue.object.kind
            column = newValue.column
        }
    }

    var parts: [NamePart] { subject.parts + [.word(field)] }

    /// Everything but the subject and the field.
    mutating func take(_ annotation: SchemaAnnotation) {
        value = annotation.value
        state = annotation.state.rawValue
        source = annotation.source.rawValue
        author = annotation.author
        changedAt = annotation.changedAt
        seenJSON = annotation.seen.flatMap { JSONValue.text(of: $0.json) }
        moreJSON = annotation.more
    }
}

/// The rules for a text that a person types or a file brings.
package enum AnnotationText {
    static let longestAuthor = 200

    /// `text` without the characters that nobody sees and that can turn the
    /// words around it.
    static func checked(_ text: String, longest: Int, isOneLine: Bool) throws -> String {
        let shown = text.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars.filter { scalar in
            scalar == "\n" || scalar == "\t" || !(isControl(scalar) || turnsText(scalar))
        }
        let checked = String(String.UnicodeScalarView(shown)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard checked.unicodeScalars.count <= longest else { throw SchemaAnnotations.Refusal.tooLong(limit: longest) }
        guard !isOneLine || !checked.contains(where: \.isNewline) else { throw SchemaAnnotations.Refusal.notOneLine }
        return checked
    }

    static func checked(_ value: String, as field: SchemaAnnotation.Field) throws -> String {
        try checked(value, longest: field.longest, isOneLine: field == .displayName)
    }

    /// Nil for one that says nothing.
    static func checked(author: String?) throws -> String? {
        let checked = try Self.checked(author ?? "", longest: longestAuthor, isOneLine: true)
        return checked.isEmpty ? nil : checked
    }

    /// One short line of a text from a file, to be shown among other words.
    /// The name of a table or column is kept as it is written, also with
    /// characters that turn the text around it, so show it through this.
    package static func shown(_ text: String) -> String {
        let line = text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
        return String(String.UnicodeScalarView(line.prefix(200)))
    }

    static func isControl(_ scalar: Unicode.Scalar) -> Bool { scalar.properties.generalCategory == .control }

    /// The embeddings, overrides and isolates of
    /// https://www.unicode.org/reports/tr9/#Directional_Formatting_Characters.
    private static func turnsText(_ scalar: Unicode.Scalar) -> Bool {
        (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
    }
}
