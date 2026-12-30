import BerryDriverKit
import BerryStore
import Foundation

/// One text that a person or a rule gave a table, a view or a part of one, such
/// as the display name of a column or the answer to what was found about an
/// index, and how far it can be relied on.
public struct SchemaAnnotation: Sendable, Equatable {
    public struct Place: Sendable, Hashable {
        public let object: SchemaObjectKey
        /// Nil for the table or view itself. An index and a constraint have
        /// their own name here, and `object` the kind that says so.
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

        /// The table and columns that a column, or the columns of a key, refer
        /// to though no foreign key says so: one `RelationshipTarget` that a
        /// person confirmed.
        public static let refersTo = Field(rawValue: "refers_to")
        /// Those that they do not refer to, as a person says who `dismissed`
        /// them: one on a line, sorted, and with a `?` behind it when it does
        /// not count until a person decides it again. It is a field of its own,
        /// so that a confirmed target and the rejected ones can stand side by
        /// side.
        public static let refersNotTo = Field(rawValue: "refers_not_to")

        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        /// The answer of a person to what `check` found.
        public static func finding(_ check: Finding.Check) -> Field { Field(rawValue: findingPrefix + check.rawValue) }

        private static let findingPrefix = "finding_"

        /// Whether it is such an answer, also to a check of a later version.
        public var isFinding: Bool { rawValue.hasPrefix(Self.findingPrefix) }

        /// Whether it says what a column refers to, or does not refer to.
        public var isRelationship: Bool { self == .refersTo || self == .refersNotTo }

        /// Whether a person says something about the database with it, instead
        /// of what a thing in it is called or for. It has no place in a list, a
        /// search or a count of names and descriptions.
        public var isAnswer: Bool { isFinding || isRelationship }

        /// Whether a person can give it `state`. A name or a description cannot
        /// be dismissed, and of a relationship each field says one of the two.
        /// What a field that is not known here can have, its own version knows.
        func takes(_ state: State) -> Bool {
            switch state {
            case .confirmed: self != .refersNotTo
            case .dismissed: !isNameOrDescription && self != .refersTo
            default: false
            }
        }

        /// The check that an answer is for.
        package var check: Finding.Check? {
            isFinding ? Finding.Check(rawValue: String(rawValue.dropFirst(Self.findingPrefix.count))) : nil
        }

        /// Whether it says what a thing is called or for. False for an answer,
        /// and for a field that this version does not know.
        public var isNameOrDescription: Bool { self == .displayName || self == .description }

        /// The most Unicode code points a value can have.
        public var longest: Int { self == .displayName ? 200 : 10_000 }
    }

    public struct State: RawRepresentable, Sendable, Hashable {
        public static let suggested = State(rawValue: "suggested")
        public static let confirmed = State(rawValue: "confirmed")
        /// A person says that what was found needs nothing done here, and the
        /// value is their reason, or that a column does not refer to what the
        /// value names.
        public static let dismissed = State(rawValue: "dismissed")

        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        /// Whether it is one that nobody but a person gives.
        var isOfAPerson: Bool { self == .confirmed || self == .dismissed }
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
    /// Where it was written, as the store has it. Nil when that is not known.
    var writtenAt: String? { origin.place }
    private var origin = Origin()

    private struct Origin: Sendable, Equatable {
        var place: String?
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
    /// Entries that have a screen beside those that the workspace shows
    /// itself. Whoever adds a screen names them. Empty while none was added.
    public struct Screens: Sendable {
        /// Fields that have a screen at a table, a view or a column.
        public var fields: Set<Field>
        /// Fields that have one there too, but whose texts hold values from
        /// rows. A person is asked before such a text goes into a file.
        public var fieldsWithRowValues: Set<Field>
        /// Kinds of places that the workspace does not know, as the kind of
        /// `Place.object`, each with the fields that have a screen there.
        public var kinds: [String: Set<Field>]

        public init(fields: Set<Field> = [], fieldsWithRowValues: Set<Field> = [], kinds: [String: Set<Field>] = [:]) {
            self.fields = fields
            self.fieldsWithRowValues = fieldsWithRowValues
            self.kinds = kinds
        }
    }

    /// Whether the workspace or one of `screens` shows it. False for an entry
    /// that is kept as it came: in a field, for a check or at a kind of place
    /// that is not known here, or where no page looks for such a text. It can
    /// hold anything, also values from rows, and nobody sees that here, so a
    /// person is asked before it goes into a file.
    ///
    /// The list of texts whose table is gone shows also these. That depends on
    /// the schema of the moment and counts for nothing here.
    public func isShown(by screens: Screens) -> Bool {
        guard place.isOfKnownKind else { return screens.kinds[place.object.kind]?.contains(field) == true }
        // The page of a table has names for it and its columns alone.
        if field.isNameOrDescription { return !place.isPart }
        // `RelationshipDecisions` lists what people said.
        if field.isRelationship { return source == .person }
        if !place.isPart, screens.fields.contains(field) || screens.fieldsWithRowValues.contains(field) { return true }
        return field.check?.known != nil
    }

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

    /// A mark of a query or of what was found, and a type, can name the schema,
    /// so after it got another name here they cannot be compared.
    mutating func forgetSchema(_ schema: String?) {
        seen?.evidence = nil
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
        // A later version knows more facts and keeps them with the others. An
        // earlier one kept with `more` what it did not know and this one does.
        var more = JSONValue.object(in: record.moreJSON)
        let kept = more.removeValue(forKey: Self.seenKey)?.object ?? [:]
        let (seen, others) = AnnotationFacts.read(kept.merging(JSONValue.object(in: record.seenJSON, level: 4)) { $1 })
        if !others.isEmpty { more[Self.seenKey] = .object(others) }
        self.init(
            place: record.subject, field: Field(rawValue: record.field), value: record.value, state: State(rawValue: record.state),
            source: Source(rawValue: record.source), author: record.author, changedAt: record.changedAt, seen: seen,
            more: JSONValue.text(of: more)
        )
        origin.place = record.place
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
    // An index and a constraint stand with their table, since on MySQL and
    // SQL Server two tables can have an index of one name. The kind of its
    // own keeps them apart from a column of the same name.
    static let indexKind = "index", constraintKind = "constraint"

    static func index(_ name: String, of table: SchemaObjectKey) -> Self {
        Self(object: SchemaObjectKey(database: table.database, name: table.name, kind: indexKind), column: name)
    }

    /// One without a name goes by its columns.
    static func constraint(_ name: String?, columns: [String], of table: SchemaObjectKey) -> Self {
        Self(
            object: SchemaObjectKey(database: table.database, name: table.name, kind: constraintKind),
            column: name ?? "(" + columns.joined(separator: ", ") + ")"
        )
    }

    /// The place of a constraint without a name after its columns got new ones.
    /// Nil for any other, and where none of them did. A column with a comma in
    /// its name is not found.
    ///
    /// - Parameter newName: gets each column as the place has it, and gives nil
    ///   for one that keeps its name. Compare the names by `NameRule`.
    public func renamingColumns(_ newName: (String) -> String?) -> Self? {
        guard let columns = listedColumns, columns.contains(where: { newName($0) != nil }) else { return nil }
        return .constraint(nil, columns: columns.map { newName($0) ?? $0 }, of: owner)
    }

    private var listedColumns: [String]? {
        guard object.kind == Self.constraintKind, let column, column.hasPrefix("("), column.hasSuffix(")") else { return nil }
        return column.dropFirst().dropLast().components(separatedBy: ", ")
    }

    /// Where an entry stands that says what `columns` refer to: at the column,
    /// or at the constraint without a name that several would have.
    static func referring(_ columns: [String], of table: SchemaObjectKey) -> Self {
        columns.count == 1 ? Self(object: table, column: columns[0]) : .constraint(nil, columns: columns, of: table)
    }

    /// The columns of such a place, nil for any other.
    var referringColumns: [String]? { isPart ? listedColumns : column.map { [$0] } }

    /// Whether it is an index or a constraint.
    var isPart: Bool { object.kind == Self.indexKind || object.kind == Self.constraintKind }

    /// The table that an index or a constraint belongs to, or the object
    /// itself. An index of a materialized view gives a table here too: the
    /// place does not say what it is of.
    public var owner: SchemaObjectKey { isPart ? object.of(kind: SchemaObjectKind.table.rawValue) : object }

    /// The same column, index or constraint of another table.
    func moved(to table: SchemaObjectKey) -> Self { Self(object: isPart ? table.of(kind: object.kind) : table, column: column) }

    /// False for something that only a later version can look up. Nobody can
    /// say here that it is gone, so its entries are kept and not offered to be
    /// moved or deleted.
    package var isOfKnownKind: Bool { isPart || [SchemaObjectKind.table, .view].contains { $0.rawValue == object.kind } }

    var parts: [NamePart] { object.parts + [.column(column)] }
}

extension SchemaObjectKey {
    var parts: [NamePart] { [.object(database), .object(name), .word(kind)] }

    func of(kind: String) -> SchemaObjectKey { SchemaObjectKey(database: database, name: name, kind: kind) }

    /// Itself, and what the entries of its indexes and constraints have in its
    /// place. Something of a kind that a later version added is alone: the
    /// indexes under its name are those of a table.
    var withParts: [SchemaObjectKey] {
        guard SchemaAnnotation.Place(object: self).isOfKnownKind else { return [self] }
        return [self, of(kind: SchemaAnnotation.Place.indexKind), of(kind: SchemaAnnotation.Place.constraintKind)]
    }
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
public enum AnnotationText {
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
        try checked(value, longest: field.longest, isOneLine: field == .displayName || field == .refersTo)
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

    /// Whether it can turn the words around it, and is left out of a text that
    /// is kept: the embeddings, overrides and isolates of
    /// https://www.unicode.org/reports/tr9/#Directional_Formatting_Characters.
    public static func turnsText(_ scalar: Unicode.Scalar) -> Bool {
        (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
    }
}
