import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// What a recorded change did to an object or to one of its parts.
enum SchemaChangeKind: Equatable, Sendable {
    case added, changed, removed
}

/// One line of the schema history under a table or view: a column, an index
/// or a foreign key that was added, changed or removed.
struct SchemaChangeRow: Identifiable, Equatable, Sendable {
    enum Subject: Hashable, Sendable {
        case column(String)
        case index(String)
        /// The key as `column → referenced table.column`.
        case foreignKey(String)
        case columnOrder
        /// Retention deleted the version before this one, so there is nothing
        /// to compare the new definition with.
        case earlierDefinitionGone
        /// A new version whose columns and indexes compare equal to the one
        /// before it. It is still listed, so a counted change never opens to
        /// an empty list.
        case unspecified
    }

    /// One attribute of a changed column or index, before and after.
    struct Attribute: Equatable, Sendable {
        enum Name: Equatable, Sendable {
            case type, nullable, defaultValue, primaryKey, columns, unique
        }

        enum Value: Equatable, Sendable {
            case text(String)
            case flag(Bool)
            /// A column without a default.
            case none
        }

        let name: Name
        let before: Value
        let after: Value
    }

    let kind: SchemaChangeKind
    let subject: Subject
    /// Only the attributes that differ; empty unless `kind` is `changed`.
    var attributes: [Attribute] = []

    var id: String { "\(kind) \(subject)" }
}

/// Everything one recorded change did to one table or view.
struct SchemaChangeGroup: Identifiable, Equatable, Sendable {
    let id: SchemaObjectKey
    /// What happened to the object itself, or nil when only its foreign keys
    /// changed.
    var change: SchemaChangeKind?
    var rows: [SchemaChangeRow] = []
}

/// The entries of one recorded change, grouped by the object they belong to,
/// in the order the objects first appear. Entries arrive a page at a time, and
/// the foreign keys of a change follow all of its objects, so a later page can
/// add rows to a group an earlier one made.
struct SchemaChangeGroups: Equatable, Sendable {
    private(set) var groups: [SchemaChangeGroup] = []
    private var positions: [SchemaObjectKey: Int] = [:]

    var isEmpty: Bool { groups.isEmpty }

    mutating func append(_ entries: [GraphReader.ChangeEntry]) {
        for entry in entries {
            let id = SchemaObjectKey(database: entry.database, name: entry.name, kind: entry.objectKind)
            let position: Int
            if let known = positions[id] {
                position = known
            } else {
                position = groups.count
                positions[id] = position
                groups.append(SchemaChangeGroup(id: id))
            }
            switch entry.kind {
            case .added:
                groups[position].change = .added
            case .removed:
                groups[position].change = .removed
            case .changed:
                groups[position].change = .changed
                groups[position].rows += Self.rows(of: entry.diff)
            case .relationAdded:
                groups[position].rows.append(SchemaChangeRow(kind: .added, subject: Self.foreignKey(of: entry, in: id)))
            case .relationRemoved:
                groups[position].rows.append(SchemaChangeRow(kind: .removed, subject: Self.foreignKey(of: entry, in: id)))
            }
        }
    }

    /// The history writes a key as `source.column -> target.column` with the
    /// source qualified. Under the source's own heading the qualifier only
    /// repeats the heading, so it is dropped; the target stays as recorded.
    private static func foreignKey(of entry: GraphReader.ChangeEntry, in group: SchemaObjectKey) -> SchemaChangeRow.Subject {
        var text = entry.relation ?? ""
        let source = group.qualifiedName + "."
        if text.hasPrefix(source) { text.removeFirst(source.count) }
        if let arrow = text.range(of: " -> ") { text.replaceSubrange(arrow, with: " → ") }
        return .foreignKey(text)
    }

    private static func rows(of diff: SchemaDefinitionDiff?) -> [SchemaChangeRow] {
        guard let diff else { return [SchemaChangeRow(kind: .changed, subject: .earlierDefinitionGone)] }
        var rows: [SchemaChangeRow] = diff.columnsChanged.map { change in
            SchemaChangeRow(kind: .changed, subject: .column(change.name), attributes: attributes(from: change.from, to: change.to))
        }
        rows += diff.columnsAdded.map { SchemaChangeRow(kind: .added, subject: .column($0)) }
        rows += diff.columnsRemoved.map { SchemaChangeRow(kind: .removed, subject: .column($0)) }
        if diff.columnsReordered { rows.append(SchemaChangeRow(kind: .changed, subject: .columnOrder)) }
        rows += diff.indexesChanged.map { change in
            SchemaChangeRow(kind: .changed, subject: .index(change.name), attributes: attributes(from: change.from, to: change.to))
        }
        rows += diff.indexesAdded.map { SchemaChangeRow(kind: .added, subject: .index($0)) }
        rows += diff.indexesRemoved.map { SchemaChangeRow(kind: .removed, subject: .index($0)) }
        return rows.isEmpty ? [SchemaChangeRow(kind: .changed, subject: .unspecified)] : rows
    }

    private static func attributes(from old: SchemaDefinition.Column, to new: SchemaDefinition.Column) -> [SchemaChangeRow.Attribute] {
        var attributes: [SchemaChangeRow.Attribute] = []
        if old.type != new.type {
            attributes.append(.init(name: .type, before: .text(old.type), after: .text(new.type)))
        }
        if old.nullable != new.nullable {
            attributes.append(.init(name: .nullable, before: .flag(old.nullable), after: .flag(new.nullable)))
        }
        if old.defaultValue != new.defaultValue {
            attributes.append(.init(
                name: .defaultValue,
                before: old.defaultValue.map(SchemaChangeRow.Attribute.Value.text) ?? .none,
                after: new.defaultValue.map(SchemaChangeRow.Attribute.Value.text) ?? .none
            ))
        }
        if old.primaryKey != new.primaryKey {
            attributes.append(.init(name: .primaryKey, before: .flag(old.primaryKey), after: .flag(new.primaryKey)))
        }
        return attributes
    }

    private static func attributes(from old: SchemaDefinition.Index, to new: SchemaDefinition.Index) -> [SchemaChangeRow.Attribute] {
        var attributes: [SchemaChangeRow.Attribute] = []
        if old.columns != new.columns {
            attributes.append(.init(
                name: .columns, before: .text(old.columns.joined(separator: ", ")), after: .text(new.columns.joined(separator: ", "))
            ))
        }
        if old.unique != new.unique {
            attributes.append(.init(name: .unique, before: .flag(old.unique), after: .flag(new.unique)))
        }
        return attributes
    }
}

extension SchemaObjectKey {
    var qualifiedName: String { database.map { "\($0).\(name)" } ?? name }

    init(_ object: SchemaObject) { self.init(database: object.database, name: object.name, kind: object.kind.rawValue) }
}

extension SchemaChangeRecord {
    /// Whether the record can be what the first check of a connection found:
    /// it only added. The oldest such record is shown as the first record,
    /// not as a change that added every table.
    var addsOnly: Bool { changed == 0 && removed == 0 && relationsRemoved == 0 }
}

/// The words of the schema history. Each line says in words whether a thing
/// was added, changed or removed, so the difference never rests on a colour,
/// and `spoken` gives VoiceOver the old and the new value in one sentence.
enum SchemaChangeText {
    static func symbol(_ kind: SchemaChangeKind?) -> String {
        switch kind {
        case .added: "plus.circle"
        case .removed: "minus.circle"
        case .changed: "pencil.circle"
        case nil: "circle"
        }
    }

    /// The object's kind with what happened to it: a view is called a view.
    /// A group without a change of its own holds foreign keys, which only a
    /// table has.
    static func caption(of group: SchemaChangeGroup) -> String {
        let isView = group.id.kind == "view"
        switch group.change {
        case .added: return isView ? L("View added") : L("Table added")
        case .changed: return isView ? L("View changed") : L("Table changed")
        case .removed: return isView ? L("View removed") : L("Table removed")
        case nil: return L("Table")
        }
    }

    /// What the history says while it holds no change, for a connection
    /// whose schema is recorded.
    static var emptyHistory: String {
        L("The schema is recorded when the connection opens and each time it is refreshed. Every change found then is listed here.")
    }

    /// The name a row is listed under, or nil for a row that is a sentence of
    /// its own.
    static func name(of row: SchemaChangeRow) -> String? {
        switch row.subject {
        case let .column(name), let .index(name), let .foreignKey(name): name
        case .columnOrder, .earlierDefinitionGone, .unspecified: nil
        }
    }

    static func caption(of row: SchemaChangeRow) -> String {
        switch (row.subject, row.kind) {
        case (.column, .added): L("Column added")
        case (.column, .changed): L("Column changed")
        case (.column, .removed): L("Column removed")
        case (.index, .added): L("Index added")
        case (.index, .changed): L("Index changed")
        case (.index, .removed): L("Index removed")
        case (.foreignKey, .removed): L("Foreign key removed")
        case (.foreignKey, _): L("Foreign key added")
        case (.columnOrder, _): L("Column order changed")
        case (.earlierDefinitionGone, _): L("The definition before this change is no longer kept, so the difference cannot be shown.")
        case (.unspecified, _): L("The definition changed. The difference is not in its columns or indexes.")
        }
    }

    static func name(of attribute: SchemaChangeRow.Attribute.Name) -> String {
        switch attribute {
        case .type: L("Type")
        case .nullable: L("Nullable")
        case .defaultValue: L("Default")
        case .primaryKey: L("Primary key")
        case .columns: L("Columns")
        case .unique: L("Unique")
        }
    }

    static func value(_ value: SchemaChangeRow.Attribute.Value) -> String {
        switch value {
        case let .text(text): text
        case let .flag(flag): flag ? L("yes") : L("no")
        case .none: L("none")
        }
    }

    /// The whole row as one sentence, with each old and new value.
    static func spoken(_ row: SchemaChangeRow) -> String {
        var parts = [[caption(of: row), name(of: row)].compactMap { $0 }.joined(separator: ": ")]
        parts += row.attributes.map { attribute in
            let name = Self.name(of: attribute.name)
            let before = value(attribute.before)
            let after = value(attribute.after)
            return L("\(name): was \(before), now \(after)")
        }
        return parts.joined(separator: ". ")
    }

    /// What a recorded change counted. A change of foreign keys alone would
    /// read as nothing without the last two parts. The first record of a
    /// connection counts what was there, since nothing of it was added then.
    static func summary(of mark: SchemaChangeRecord, isFirstRecord: Bool = false) -> String {
        if isFirstRecord { return L("First recorded check: \(mark.added) objects") }
        return joined([L("\(mark.added) added · \(mark.changed) changed · \(mark.removed) removed")], keysOf: mark)
    }

    /// What a recorded change did to one table or view: `mark` counts it alone.
    static func summary(of mark: SchemaChangeRecord, only object: SchemaObjectKey) -> String {
        let kinds: [(Int, SchemaChangeKind)] = [(mark.added, .added), (mark.changed, .changed), (mark.removed, .removed)]
        let changes = kinds.filter { $0.0 > 0 }.map { caption(of: SchemaChangeGroup(id: object, change: $0.1)) }
        return joined(changes, keysOf: mark)
    }

    private static func joined(_ changes: [String], keysOf mark: SchemaChangeRecord) -> String {
        var parts = changes
        if mark.relationsAdded > 0 { parts.append(L("Foreign keys added: \(mark.relationsAdded)")) }
        if mark.relationsRemoved > 0 { parts.append(L("Foreign keys removed: \(mark.relationsRemoved)")) }
        return parts.joined(separator: " · ")
    }
}
