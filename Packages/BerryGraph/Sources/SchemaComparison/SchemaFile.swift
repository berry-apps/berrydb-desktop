import BerryCore
import BerryDriverKit
import BerryStore
import Foundation

/// A schema as a file that can be kept in version control. The format is
/// described in `docs/schema-file.md`; what changes here changes there.
///
/// Every value has a line of its own and everything without an order of its
/// own is sorted, so the same schema gives the same lines whatever order the
/// server lists it in.
public enum SchemaFile {
    public enum Failure: Error, Equatable {
        case tooLarge
        /// Another kind of file.
        case notSchemaFile
        /// A schema file that is cut off or was changed so that it no longer
        /// makes sense.
        case damaged
        case newerVersion(Int)
        /// Of a kind of server that this version of the app does not know.
        case unknownEngine(String)
        /// The file is fine, and was made of other schemas.
        case schemasNotCovered([String])
    }

    public static let format = "berrydb-schema"
    /// The highest that can be read. Raised when an earlier version of the app
    /// would misread the file, so that it refuses it instead.
    public static let version = 2
    public static let fileExtension = "berryschema.json"
    /// Enough for thousands of tables with dozens of columns. A file is held
    /// in memory as a whole and as what it says.
    public static let largest = 64 << 20

    /// JSON has no comments, so a file with defaults that are kept back says so
    /// in a value of its own. Nothing reads it.
    static let note = "Default values that can hold a password were masked before this was saved, and \(TableRules.keptBack) stands for each. "
        + "A comparison does not compare them and names their columns."

    /// - Parameter snapshot: read from a server. What a server said when it
    ///   refused to show something is left out, since it can name accounts and
    ///   hosts.
    public static func data(of snapshot: SchemaSnapshot) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(Document(snapshot)) + Data("\n".utf8)
        // Not kept as a file that could not be opened again.
        guard data.count <= largest else { throw Failure.tooLarge }
        return data
    }

    /// One table or view in the same form, on one line.
    static func text(of object: SchemaSnapshot.Object) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(Entry(object)), as: UTF8.self)
    }

    /// Nil for a text that is not from `text(of:)`.
    static func object(from text: String) -> SchemaSnapshot.Object? {
        (try? JSONDecoder().decode(Entry.self, from: Data(text.utf8)))?.object
    }

    public static func snapshot(from data: Data) throws -> SchemaSnapshot {
        guard data.count <= largest else { throw Failure.tooLarge }
        let decoder = JSONDecoder()
        if let document = try? decoder.decode(Document.self, from: data), document.format == format,
           (1...version).contains(document.formatVersion), let snapshot = document.snapshot {
            return snapshot
        }
        // Only a file that cannot be used is read again, to say why.
        throw failure(of: data, format: format, version: version)
    }

    /// The same for a text that is not parsed. What is cut off is no JSON any
    /// more, so the marker is looked for at the beginning.
    static func unparsed(_ data: Data, format: String) -> Failure {
        data.prefix(4_096).range(of: Data("\"\(format)\"".utf8)) != nil ? .damaged : .notSchemaFile
    }

    /// Why `data` cannot be used as a file of `format`, which has its marker
    /// before every list.
    static func failure(of data: Data, format: String, version: Int) -> Failure {
        guard let header = try? JSONDecoder().decode(Header.self, from: data), header.format == format else {
            return unparsed(data, format: format)
        }
        guard let found = header.formatVersion, found >= 1 else { return .damaged }
        if found > version { return .newerVersion(found) }
        if let engine = header.engine, SchemaSnapshot.Engine(rawValue: engine) == nil { return .unknownEngine(AnnotationText.shown(engine)) }
        return .damaged
    }
}

extension SchemaSnapshot {
    /// The schema as a file for others gets it when a person chooses so: with
    /// `TableRules.keptBack` for each default that
    /// `SchemaDefinition.Column.withoutSecrets` keeps back as a whole, where
    /// the column has the name of a secret and does not only speak of one. A
    /// person is asked here, and what is masked is missing in every comparison.
    ///
    /// - Returns: also those columns, with their tables. None when there is
    ///   nothing to choose.
    package func keepingBackSecrets() -> (schema: SchemaSnapshot, columns: [String]) {
        var columns: [String] = []
        let objects = objects.map { object -> Object in
            let defined: [SchemaDefinition.Column] = object.definition?.columns ?? []
            let names = defined.filter { column in
                column.defaultValue != TableRules.keptBack && ValueMask.namesSecret(column.name)
                    && column.withoutSecrets().defaultValue == TableRules.keptBack
            }.map(\.name)
            guard !names.isEmpty else { return object }
            columns += names.map(object.key.path)
            func masked(_ definition: SchemaDefinition) -> SchemaDefinition {
                let given = definition.columns.map { column in
                    names.contains(column.name) ? column.replacingDefault { _ in TableRules.keptBack } : column
                }
                return SchemaDefinition(columns: given, indexes: definition.indexes)
            }
            var given = Object(key: object.key, definition: object.definition.map(masked), rules: object.rules, unread: object.unread)
            // The file has the default in both forms where they differ.
            given.listed = object.listed.map(masked)
            given.unrecorded = object.unrecorded
            return given
        }
        return (with(objects), columns.sorted())
    }
}

/// What every version of the format has.
private struct Header: Decodable {
    let format: String?
    let formatVersion: Int?
    let engine: String?

    enum CodingKeys: String, CodingKey {
        case format, engine
        case formatVersion = "format_version"
    }
}

private struct Document: Codable {
    let format: String
    let formatVersion: Int
    let note: String?
    let writtenAt: String
    let engine: String
    let engineVersion: String
    /// Of SQL Server alone, whose texts can name it.
    let database: String?
    let collation: String?
    let seesEverything: Bool?
    let schemas: [String]
    let isWholeDatabase: Bool
    let objects: [Entry]

    enum CodingKeys: String, CodingKey {
        case format, note, engine, database, collation, schemas, objects
        case formatVersion = "format_version", writtenAt = "written_at", engineVersion = "engine_version"
        case seesEverything = "sees_everything", isWholeDatabase = "whole_database"
    }

    init(_ snapshot: SchemaSnapshot) {
        format = SchemaFile.format
        let hasKeptBack = snapshot.objects.contains { object in
            object.definition?.columns.contains { $0.defaultValue == TableRules.keptBack } == true
        }
        // The reader of 2 knows what the mark stands for.
        formatVersion = hasKeptBack ? 2 : 1
        note = hasKeptBack ? SchemaFile.note : nil
        writtenAt = snapshot.readAt.formatted(.iso8601)
        engine = snapshot.engine.rawValue
        engineVersion = snapshot.version
        database = snapshot.engine == .sqlserver ? snapshot.facts?.database : nil
        collation = snapshot.facts?.collation
        seesEverything = snapshot.facts?.seesEverything
        schemas = (snapshot.limitedTo ?? snapshot.schemas).sorted()
        isWholeDatabase = snapshot.limitedTo == nil
        objects = snapshot.objects.map { Entry($0) }.sorted { $0.order < $1.order }
    }

    /// One short line, whoever wrote the file: it is shown among other words.
    private var shownVersion: String {
        let line = engineVersion.prefix { !$0.isNewline }.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return String(String(String.UnicodeScalarView(line)).prefix(80))
    }

    /// Nil when the parts do not fit together.
    var snapshot: SchemaSnapshot? {
        guard let known = SchemaSnapshot.Engine(rawValue: engine), let date = try? Date(writtenAt, strategy: .iso8601) else { return nil }
        let read = objects.compactMap(\.object)
        let version = shownVersion
        guard read.count == objects.count, Set(read.map(\.key)).count == read.count else { return nil }
        let facts = seesEverything.map {
            CatalogFacts(database: database, collation: collation, seesEverything: $0, version: version)
        }
        var snapshot = SchemaSnapshot(
            engine: known, version: version, readAt: date, schemas: schemas, objects: read, facts: facts
        )
        snapshot.origin = .file
        snapshot.limitedTo = isWholeDatabase ? nil : schemas
        return snapshot
    }
}

private struct Entry: Codable {
    struct Column: Codable {
        let name: String
        let type: String
        let nullable: Bool
        let defaultValue: String?
        let isPrimaryKey: Bool?
        /// As the schema history writes them, where that differs.
        let listedType: String?
        let listedDefault: String?

        enum CodingKeys: String, CodingKey {
            case name, type, nullable
            case defaultValue = "default", isPrimaryKey = "primary_key", listedType = "listed_type", listedDefault = "listed_default"
        }
    }

    enum NotRead: String, Codable {
        case refused, failed
        case noAnswer = "no_answer"
    }

    let schema: String?
    let name: String
    let kind: String
    let notRead: NotRead?
    let columns: [Column]?
    let indexes: [SchemaDefinition.Index]?
    let rules: TableRules?
    /// The types of generated columns that `columns` leaves out.
    let generatedTypes: [String: String]?
    let systemNames: [String]?
    /// The facts that the schema history did not have, in a copy of a past
    /// state.
    let notRecorded: [String]?

    enum CodingKeys: String, CodingKey {
        case schema, name, kind, columns, indexes, rules
        case notRead = "not_read", generatedTypes = "generated_types", systemNames = "system_names", notRecorded = "not_recorded"
    }

    var order: (String, String, String) { (schema ?? "", name, kind) }

    init(_ object: SchemaSnapshot.Object) {
        schema = object.key.database
        name = object.key.name
        kind = object.key.kind
        notRead = switch object.unread {
        case nil: nil
        case .refused?: .refused
        case .failed?: .failed
        case .noAnswer?: .noAnswer
        }
        let listed = Dictionary((object.listed?.columns ?? []).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        columns = object.definition?.columns.map { column in
            let other = listed[column.name] ?? column
            return Column(
                name: column.name, type: column.type, nullable: column.nullable, defaultValue: column.defaultValue,
                isPrimaryKey: column.primaryKey ? true : nil, listedType: other.type == column.type ? nil : other.type,
                listedDefault: other.defaultValue == column.defaultValue ? nil : other.defaultValue
            )
        }
        indexes = object.definition?.indexes
        rules = object.rules?.inFixedOrder
        let types = (object.rules?.columns ?? []).compactMap { column in column.declared.map { (column.name, $0) } }
        generatedTypes = types.isEmpty ? nil : Dictionary(types, uniquingKeysWith: { first, _ in first })
        systemNames = object.rules?.systemNames?.sorted()
        notRecorded = object.unrecorded.isEmpty ? nil : object.unrecorded.sorted()
    }

    /// Nil when the entry says neither what the object is nor why not.
    var object: SchemaSnapshot.Object? {
        guard kind == "table" || kind == "view", (columns == nil) == (notRead != nil) else { return nil }
        let unread: SchemaSnapshot.Unread? = switch notRead {
        case nil: nil
        case .refused?: .refused("")
        case .failed?: .failed("")
        case .noAnswer?: .noAnswer
        }
        let known = columns ?? []
        guard Set(known.map(\.name)).count == known.count else { return nil }
        var rules = self.rules
        rules?.systemNames = systemNames.map(Set.init)
        for (name, type) in generatedTypes ?? [:] {
            guard let place = rules?.columns.firstIndex(where: { $0.name == name }) else { return nil }
            rules?.columns[place].declared = type
        }
        var object = SchemaSnapshot.Object(
            key: SchemaObjectKey(database: schema, name: name, kind: kind), definition: columns.map { definition($0, isListed: false) },
            rules: rules, unread: unread
        )
        if known.contains(where: { $0.listedType != nil || $0.listedDefault != nil }) {
            object.listed = definition(known, isListed: true)
        }
        object.unrecorded = Set(notRecorded ?? [])
        return object
    }

    private func definition(_ columns: [Column], isListed: Bool) -> SchemaDefinition {
        let all = columns.map { column in
            SchemaDefinition.Column(
                name: column.name, type: isListed ? column.listedType ?? column.type : column.type, nullable: column.nullable,
                defaultValue: isListed ? column.listedDefault ?? column.defaultValue : column.defaultValue,
                primaryKey: column.isPrimaryKey == true
            )
        }
        return SchemaDefinition(columns: all, indexes: indexes ?? [])
    }
}

extension TableRules {
    /// The servers list these in no order that they promise. The order of the
    /// columns within a key or an index has a meaning and stays.
    fileprivate var inFixedOrder: TableRules {
        var rules = self
        rules.columns.sort { $0.name < $1.name }
        for place in rules.columns.indices { rules.columns[place].unknown?.sort() }
        rules.constraints.sort { $0.order < $1.order }
        for place in rules.constraints.indices { rules.constraints[place].unknown?.sort() }
        rules.indexes.sort { $0.name < $1.name }
        for place in rules.indexes.indices { rules.indexes[place].unknown?.sort() }
        rules.foreignKeys.sort { $0.order < $1.order }
        rules.unknown?.sort()
        return rules
    }
}

extension TableRules.Constraint {
    fileprivate var order: (String, String, String, String) {
        (kind.rawValue, name ?? "", (columns ?? []).joined(separator: "\n"), definition ?? "")
    }
}

extension TableRules.ForeignKey {
    fileprivate var order: (String, String, String, String) {
        (name ?? "", columns.joined(separator: "\n"), "\(referencedSchema ?? "").\(referencedTable ?? "")", referencedColumns.joined(separator: "\n"))
    }
}
