import BerryCore
import BerryStore
import Foundation

/// Names and descriptions as a file to share or to keep in version control.
/// The format is described in `docs/names-file.md`; what changes here changes
/// there.
///
/// Every value has a line of its own and the entries are sorted, so the same
/// entries give the same file. It has no date of its own for that reason.
public enum AnnotationFile {
    /// What was not taken, by names to show. A damaged file can have a
    /// hundred thousand of them, so only the first ones are named.
    public struct LeftOut: Sendable, Equatable {
        public static let most = 100

        public private(set) var names: [String] = []
        /// Of all, also those without a name here.
        public private(set) var count = 0

        public init(_ names: [String] = []) { add(names) }

        mutating func add(_ more: [String]) {
            names += more.prefix(max(0, Self.most - names.count))
            count += more.count
        }
    }

    public struct Contents: Sendable {
        public let engine: SchemaSnapshot.Engine
        /// Nil where the schemas are the databases, and for a file.
        public let database: String?
        public let annotations: [SchemaAnnotation]
        /// Sections and entries this version cannot use, by names to show.
        public let leftOut: LeftOut

        public init(
            engine: SchemaSnapshot.Engine, database: String?, annotations: [SchemaAnnotation], leftOut: LeftOut = LeftOut()
        ) {
            self.engine = engine
            self.database = database
            self.annotations = annotations
            self.leftOut = leftOut
        }

        /// The date of the latest entry.
        public var changedAt: Date? { annotations.map(\.changedAt).max() }
    }

    public static let format = "berrydb-names"
    /// Raised only when an earlier version of the app would misread the file.
    /// It then refuses it. A new key does not raise it.
    public static let version = 1
    public static let fileExtension = "berrynames.json"

    /// Arrays and objects in each other, the file itself as the first. Reading
    /// them takes one call in another for each level, and a background task has
    /// a stack of half a megabyte.
    static let deepest = 32
    /// Values, with arrays and objects. One with every key of an entry has
    /// about 20, so this is twice what 100,000 of them need. An array of as
    /// many numbers, which take longest, would keep the app busy for some ten
    /// seconds.
    static let mostValues = 4_000_000

    private enum Key {
        static let format = "format", version = "format_version", engine = "engine", database = "database", names = "names"
        static let all: Set = [format, version, engine, database, names]
    }

    private enum EntryKey {
        static let schema = "schema", name = "name", kind = "kind", column = "column", field = "field", value = "value"
        static let state = "state", source = "source", author = "author", changedAt = "changed_at"
    }

    // MARK: Writing

    /// - Parameter annotations: all of them are written. Ask a person before
    ///   those go along that `SchemaAnnotation.isShown(by:)` is false for, or
    ///   whose field holds values from rows.
    /// - Parameter database: as the server calls it, never a path or the name
    ///   of the connection.
    /// - Parameter withAuthors: whether the names of people go along. Without
    ///   them, what a later version added is left out too, since this one
    ///   cannot tell whether it names somebody.
    /// - Returns: `masked` counts the entries in which a password was
    ///   replaced. `leftOut` names those that `contents(from:)` would not
    ///   read, such as one for a table with a line break in its name.
    public static func data(
        of annotations: [SchemaAnnotation], engine: SchemaSnapshot.Engine, database: String?, withAuthors: Bool
    ) throws -> (data: Data, masked: Int, leftOut: LeftOut) {
        var masked = 0
        var leftOut = LeftOut()
        var entries: [JSONValue] = []
        for annotation in annotations.sorted(by: { $0.order < $1.order }) {
            var shared = annotation
            shared.value = AnnotationFacts.withoutPasswords(annotation.value)
            let more = JSONValue.object(JSONValue.object(in: annotation.more))
            let clean = more.replacingTexts(AnnotationFacts.withoutPasswords)
            if clean != more { shared.more = clean.object.flatMap { JSONValue.text(of: $0) } }
            if !withAuthors { (shared.author, shared.more) = (nil, nil) }
            let entry = JSONValue.object(keys(of: shared))
            guard read(entry, now: annotation.changedAt) != nil else {
                leftOut.add([label(of: annotation)])
                continue
            }
            if shared.value != annotation.value || (withAuthors && clean != more) { masked += 1 }
            entries.append(entry)
        }
        var document: [String: JSONValue] = [
            Key.format: .string(format), Key.version: .number(Decimal(version)), Key.engine: .string(engine.rawValue),
            Key.names: .array(entries),
        ]
        document[Key.database] = database.map(JSONValue.string)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(document) + Data("\n".utf8)
        // Not kept as a file that could not be opened again.
        guard data.count <= SchemaFile.largest, let extent = JSONText.extent(of: data), extent.values <= mostValues else {
            throw SchemaFile.Failure.tooLarge
        }
        return (data: data, masked: masked, leftOut: leftOut)
    }

    /// What this version knows is written over what it does not.
    private static func keys(of annotation: SchemaAnnotation) -> [String: JSONValue] {
        var entry = JSONValue.object(in: annotation.more)
        let seen = (entry[SchemaAnnotation.seenKey]?.object ?? [:]).merging(annotation.seen?.json ?? [:]) { $1 }
        entry[SchemaAnnotation.seenKey] = seen.isEmpty ? nil : .object(seen)
        entry[EntryKey.schema] = annotation.place.object.database.map(JSONValue.string)
        entry[EntryKey.name] = .string(annotation.place.object.name)
        entry[EntryKey.kind] = .string(annotation.place.object.kind)
        entry[EntryKey.column] = annotation.place.column.map(JSONValue.string)
        entry[EntryKey.field] = .string(annotation.field.rawValue)
        entry[EntryKey.value] = .string(annotation.value)
        entry[EntryKey.state] = .string(annotation.state.rawValue)
        entry[EntryKey.source] = .string(annotation.source.rawValue)
        entry[EntryKey.author] = annotation.author.map(JSONValue.string)
        // Never later than the entry here, so that a file does not win over
        // what it was made of.
        let second = Date(timeIntervalSince1970: annotation.changedAt.timeIntervalSince1970.rounded(.down))
        entry[EntryKey.changedAt] = .string(second.formatted(.iso8601))
        return entry
    }

    // MARK: Reading

    /// Names of tables and of their parts, in code points. MySQL allows 64
    /// (https://dev.mysql.com/doc/refman/8.4/en/identifier-length.html) and SQL
    /// Server 128
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/databases/database-identifiers).
    private static let longestName = 1_000

    /// Throws `SchemaFile.Failure`. An entry that cannot be used does not stop
    /// the others: it is named in `Contents.leftOut`.
    ///
    /// - Parameter now: a later date is taken for this one. A clock that is
    ///   ahead would otherwise win over every suggestion to come.
    public static func contents(from data: Data, now: Date = Date()) throws -> Contents {
        if let reason = refusal(of: data) { throw reason }
        guard let document = try? JSONDecoder().decode([String: JSONValue].self, from: data), document[Key.format] == .string(format),
              case .number(let found)? = document[Key.version], (1...version).contains(where: { Decimal($0) == found }),
              case .string(let name)? = document[Key.engine], let engine = SchemaSnapshot.Engine(rawValue: name),
              case .array(let entries)? = document[Key.names]
        else { throw SchemaFile.failure(of: data, format: format, version: version) }

        var leftOut = LeftOut(document.keys.filter { !Key.all.contains($0) }.sorted().map(AnnotationText.shown))
        var database: String?
        if case .string(let name)? = document[Key.database], !name.isEmpty { database = AnnotationText.shown(name) }
        var annotations: [SchemaAnnotation] = []
        for (place, entry) in entries.enumerated() {
            if let annotation = read(entry, now: now) {
                annotations.append(annotation)
            } else {
                leftOut.add([label(of: entry) ?? "\(Key.names)[\(place)]"])
            }
        }
        leftOut.add(removeRepeated(from: &annotations) { PlaceIndex<Int>.key($0) })
        return Contents(engine: engine, database: database, annotations: annotations, leftOut: leftOut)
    }

    /// Why `data` is not even parsed.
    static func refusal(of data: Data, mostValues: Int = AnnotationFile.mostValues) -> SchemaFile.Failure? {
        guard data.count <= SchemaFile.largest else { return .tooLarge }
        guard let extent = JSONText.extent(of: data), extent.levels <= deepest else { return SchemaFile.unparsed(data, format: format) }
        return extent.values <= mostValues ? nil : .tooLarge
    }

    /// Takes out the entries that share a place and a field, and returns their
    /// names: which of the texts is meant, only a person can say.
    ///
    /// - Parameter key: equal for the parts of what is one place.
    static func removeRepeated(from annotations: inout [SchemaAnnotation], key: ([NamePart]) -> String) -> [String] {
        let counts = Dictionary(annotations.map { (key($0.parts), 1) }, uniquingKeysWith: +)
        guard counts.count < annotations.count else { return [] }
        let repeated = annotations.filter { counts[key($0.parts)] != 1 }
        annotations.removeAll { counts[key($0.parts)] != 1 }
        return Set(repeated.map { label(of: $0) }).sorted()
    }

    /// Nil for an entry that this version cannot use.
    private static func read(_ entry: JSONValue, now: Date) -> SchemaAnnotation? {
        guard case .object(let object) = entry else { return nil }
        var texts = Texts(rest: object)
        let schema = texts.take(EntryKey.schema), column = texts.take(EntryKey.column), author = texts.take(EntryKey.author)
        guard let name = texts.take(EntryKey.name), let kind = texts.take(EntryKey.kind), let field = texts.take(EntryKey.field),
              let written = texts.take(EntryKey.value), let state = texts.take(EntryKey.state), let source = texts.take(EntryKey.source),
              let date = texts.take(EntryKey.changedAt), texts.areReadable,
              [schema, name, column].allSatisfy({ $0.map(isName) ?? true }), [kind, field, state, source].allSatisfy(isWord),
              let changedAt = try? Date(date, strategy: .iso8601), changedAt >= Date(timeIntervalSince1970: 0)
        else { return nil }

        let text = SchemaAnnotation.Field(rawValue: field)
        let value: String, person: String?
        do {
            value = try AnnotationText.checked(written, as: text)
            person = try AnnotationText.checked(author: author)
        } catch {
            return nil
        }
        guard !value.isEmpty else { return nil }

        var more = texts.rest
        var seen: AnnotationFacts?
        if let value = more.removeValue(forKey: SchemaAnnotation.seenKey), value != .null {
            guard let facts = value.object else { return nil }
            let (known, others) = AnnotationFacts.read(facts)
            seen = known
            if !others.isEmpty { more[SchemaAnnotation.seenKey] = .object(others) }
        }
        let rest = JSONValue.text(of: more)
        guard SchemaAnnotation.size(more: rest, seen: seen) <= SchemaAnnotation.largestMore, more.values.allSatisfy(\.isReadable) else { return nil }

        // Only a person confirms or dismisses, also in the eyes of a version
        // that does not know the source.
        let origin = SchemaAnnotation.Source(rawValue: source), given = SchemaAnnotation.State(rawValue: state)
        let isSuggestion = given.isOfAPerson && (origin != .person || !text.takes(given))
        return SchemaAnnotation(
            place: SchemaAnnotation.Place(object: SchemaObjectKey(database: schema, name: name, kind: kind), column: column), field: text,
            value: value, state: isSuggestion ? .suggested : given, source: origin, author: person,
            changedAt: min(changedAt, now), seen: seen, more: rest
        )
    }

    /// Takes the texts out of an entry. What is left belongs to a later
    /// version.
    private struct Texts {
        var rest: [String: JSONValue]
        /// False after a key had something else than a text.
        var areReadable = true

        init(rest: [String: JSONValue]) { self.rest = rest }

        mutating func take(_ key: String) -> String? {
            guard let value = rest.removeValue(forKey: key), value != .null else { return nil }
            guard case .string(let text) = value, !text.isEmpty else {
                areReadable = false
                return nil
            }
            return text
        }
    }

    /// It has to be the name on the server, so nothing in it is changed.
    private static func isName(_ text: String) -> Bool {
        text.unicodeScalars.count <= longestName && !text.unicodeScalars.contains(where: AnnotationText.isControl)
    }

    /// Kinds, fields, states and sources, also those of a later version.
    private static func isWord(_ text: String) -> Bool {
        text.utf8.count <= 64 && text.utf8.allSatisfy { byte in
            (0x61...0x7A).contains(byte) || (0x30...0x39).contains(byte) || byte == 0x5F
        }
    }

    // MARK: Names to show

    private static func label(of annotation: SchemaAnnotation) -> String {
        let place = annotation.place
        return label([place.object.database, place.object.name, place.column], annotation.field.rawValue)
    }

    private static func label(of entry: JSONValue) -> String? {
        guard case .object(let object) = entry else { return nil }
        var texts = Texts(rest: object)
        guard let name = texts.take(EntryKey.name) else { return nil }
        return label([texts.take(EntryKey.schema), name, texts.take(EntryKey.column)], texts.take(EntryKey.field) ?? "")
    }

    private static func label(_ names: [String?], _ field: String) -> String {
        let place = names.compactMap { $0 }.map(AnnotationText.shown).joined(separator: ".")
        return field.isEmpty ? place : "\(place): \(AnnotationText.shown(field))"
    }
}

extension SchemaAnnotation {
    /// Of the entries in a file.
    fileprivate var order: (String, String, String, String, String) {
        (place.object.database ?? "", place.object.name, place.object.kind, place.column ?? "", field.rawValue)
    }
}
