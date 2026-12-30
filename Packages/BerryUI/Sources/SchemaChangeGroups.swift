import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// What a recorded change did to an object or to one of its parts.
enum SchemaChangeKind: Equatable, Sendable {
    case added, changed, removed
}

/// One line of the schema history under a table or view: a column, an index,
/// a constraint or the like that was added, changed or removed.
struct SchemaChangeRow: Identifiable, Equatable, Sendable {
    enum Subject: Hashable, Sendable {
        case column(String)
        case index(String)
        /// The key as `column → referenced table.column`.
        case foreignKey(String)
        /// A primary key, a unique constraint, a check or an exclusion.
        case constraint(TableRuleChange.Part, String)
        case viewQuery
        /// The options of the table or view itself.
        case options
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
            /// By the name `TableRuleChange.Fact` has.
            case rule(String)
        }

        enum Value: Equatable, Sendable {
            case text(String)
            case flag(Bool)
            /// A column without a default, or another property that is not
            /// there.
            case none
            /// The server does not give it to this account.
            case unreadable
        }

        let name: Name
        let before: Value
        let after: Value
    }

    let kind: SchemaChangeKind
    let subject: Subject
    /// Those that differ; of what was added or removed, those of its rules.
    var attributes: [Attribute] = []

    var id: String { "\(kind) \(subject)" }
}

/// Everything one recorded change did to one table or view.
struct SchemaChangeGroup: Identifiable, Equatable, Sendable {
    let id: SchemaObjectKey
    /// What happened to the object itself, or nil when only its foreign keys
    /// or its rules changed.
    var change: SchemaChangeKind?
    var rows: [SchemaChangeRow] = []
}

/// What one recorded change did to a function, procedure or trigger. It stands
/// beside the tables and views of the change and not among their rows: a
/// trigger can be of a table that did not change.
struct RoutineChangeRow: Identifiable, Equatable, Sendable {
    /// One side of the change. Its masked text is read only when the row is
    /// looked at, since a change can hold thousands.
    struct Version: Equatable, Sendable {
        let id: Int64
        /// Why there is no text of it, or not the one of the last reading.
        let gap: RoutineGap?
    }

    /// What a trigger does now, where that is told in a line of its own.
    enum Switch: Equatable, Sendable {
        case turnedOff, turnedOn
        /// It is new in the list and does not run.
        case isOff
    }

    let routine: RoutineID
    let kind: RoutineChange.Kind
    /// The facts beside the text that differ.
    let attributes: [SchemaChangeRow.Attribute]
    let turned: Switch?
    /// Nil for one that was not there, and when that version is deleted.
    let before: Version?
    let after: Version?
    /// The start of the reading that found it.
    let foundAt: Date?

    /// Whether only the version before is left.
    var isGone: Bool { kind == .removed || kind == .noLongerListed }

    /// Whether the card shows a text. One that was added has its text on its
    /// page.
    var showsText: Bool { kind == .changed || isGone }

    /// One change can remove a routine and add it again.
    var id: [Int64] { [before, after].compactMap { $0?.id } }

    init(_ change: RoutineChange) {
        routine = change.id
        kind = change.kind
        before = change.before.map { Version(id: $0.id, gap: $0.entry.gap) }
        after = change.after.map { Version(id: $0.id, gap: $0.entry.gap) }
        foundAt = change.after?.firstSeen ?? change.before?.removedAt
        let old = change.before?.entry, new = change.after?.entry
        switch (old?.facts.isDisabled, new?.facts.isDisabled) {
        case (false?, true?): turned = .turnedOff
        case (true?, false?): turned = .turnedOn
        case (_, true?) where change.kind == .added || change.kind == .nowListed: turned = .isOff
        default: turned = nil
        }
        // Facts that a later version of the app stored read as empty here,
        // which is no difference.
        if let old, let new, old.gap != .unknown, new.gap != .unknown {
            // `turned` tells it where both sides are known.
            let hasState = (old.facts.isDisabled == nil) != (new.facts.isDisabled == nil)
            attributes = zip(Self.facts(of: old, hasState: hasState), Self.facts(of: new, hasState: hasState)).compactMap { before, after in
                guard before.value != after.value else { return nil }
                return SchemaChangeRow.Attribute(name: .rule(before.name), before: before.value, after: after.value)
            }
        } else {
            attributes = []
        }
    }

    /// The names are those that `SchemaChangeText.ruleName(_:)` knows.
    private static func facts(of entry: RoutineEntry, hasState: Bool) -> [(name: String, value: SchemaChangeRow.Attribute.Value)] {
        func text(_ text: String?) -> SchemaChangeRow.Attribute.Value { text.map { .text($0) } ?? .none }
        let facts = entry.facts
        return [
            ("signature", text(facts.signature)), ("language", text(facts.language)),
            ("runs_as", text(facts.runsAs.map(RoutineWording.account))),
            ("runs_at", text(RoutineWording.times(facts))),
            ("settings", text(facts.settings.isEmpty ? nil : facts.settings.joined(separator: ", "))),
            ("state", hasState ? text(facts.isDisabled.map { $0 ? L("Turned off") : L("Turned on") }) : .none),
        ]
    }
}

/// A setting can be a password that the mask did not find.
extension RoutineChangeRow: CustomStringConvertible, CustomReflectable {
    var description: String { "RoutineChangeRow(\(id))" }
    var customMirror: Mirror { Mirror(self, children: []) }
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
            case .rulesChanged:
                for change in entry.rules ?? [] { Self.add(change, to: &groups[position].rows) }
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

    /// Adds what a change of rules says to the row of the same column or
    /// index, and puts a whole foreign key in the place of its columns.
    private static func add(_ change: TableRuleChange, to rows: inout [SchemaChangeRow]) {
        let kind: SchemaChangeKind = switch change.kind {
        case .added: .added
        case .changed: .changed
        case .removed: .removed
        }
        var name = change.name ?? ""
        if change.name == nil, let fact = change.facts.first(where: { $0.after != nil || $0.before != nil }) {
            name = fact.after ?? fact.before ?? ""
        }
        let subject: SchemaChangeRow.Subject = switch change.part {
        case .foreignKey: .foreignKey((change.relation ?? name).replacingOccurrences(of: " -> ", with: " → "))
        case .index: .index(name)
        case .column: .column(name)
        case .viewQuery: .viewQuery
        case .table: .options
        case .primaryKey, .unique, .check, .exclusion: .constraint(change.part, name)
        }
        // What the row of a foreign key is called by.
        let named: Set<String> = change.part == .foreignKey && kind != .changed ? ["columns", "references"] : []
        var attributes = change.facts.filter { !named.contains($0.name) }.map { fact in
            let isFlag = ["unique", "enforced", "validated", "invisible", "valid"].contains(fact.name)
            func value(_ text: String?) -> SchemaChangeRow.Attribute.Value {
                text.map { isFlag ? .flag($0 == "true") : .text($0) } ?? .none
            }
            return SchemaChangeRow.Attribute(
                name: Self.name(of: fact.name), before: value(fact.before),
                after: fact.isUnreadable == true ? .unreadable : value(fact.after)
            )
        }
        if change.part == .foreignKey { removePairs(of: change, from: &rows) }
        if change.part == .index || change.part == .column, let place = rows.firstIndex(where: { $0.subject == subject }) {
            guard rows[place].kind != .removed else { return }
            let known = rows[place].attributes.map(\.name)
            attributes.removeAll { known.contains($0.name) }
            rows[place].attributes += attributes
        } else {
            rows.removeAll { $0.subject == .unspecified }
            rows.append(SchemaChangeRow(kind: kind, subject: subject, attributes: attributes))
        }
    }

    /// Removes the rows of the column pairs of a key that has a row of its
    /// own. One that got other columns or another target has the pairs of its
    /// old form among the removed ones and those of its new form among the
    /// added ones.
    private static func removePairs(of change: TableRuleChange, from rows: inout [SchemaChangeRow]) {
        guard let relation = change.relation, let arrow = relation.range(of: ") -> ") else { return }
        let columns = String(relation[..<arrow.lowerBound].dropFirst())
        let target = String(relation[arrow.upperBound...])
        func before(_ name: String) -> String? { change.facts.first { $0.name == name }?.before }
        switch change.kind {
        case .added: remove(.added, columns, target, from: &rows)
        case .removed: remove(.removed, columns, target, from: &rows)
        case .changed:
            guard change.facts.contains(where: { $0.name == "columns" || $0.name == "references" }) else { return }
            remove(.added, columns, target, from: &rows)
            remove(.removed, before("columns") ?? columns, before("references") ?? target, from: &rows)
        }
    }

    /// `target` is `table (column, …)`. A server that does not tell it gives
    /// `?`, and then the column alone has to do.
    private static func remove(_ kind: SchemaChangeKind, _ columns: String, _ target: String, from rows: inout [SchemaChangeRow]) {
        let own = columns.components(separatedBy: ", ")
        var table: String?
        var referenced: [String] = []
        if let open = target.range(of: " (", options: .backwards) {
            table = String(target[..<open.lowerBound])
            referenced = target[open.upperBound...].dropLast().components(separatedBy: ", ")
        }
        for (place, column) in own.enumerated() {
            let found = rows.firstIndex { row in
                guard row.kind == kind, case .foreignKey(let text) = row.subject, text.hasPrefix(column + " → ") else { return false }
                guard let table else { return true }
                let end = text.dropFirst(column.count + 3)
                return referenced.count == own.count ? end == "\(table).\(referenced[place])" : end.hasPrefix(table + ".")
            }
            if let found { rows.remove(at: found) }
        }
    }

    private static func name(of fact: String) -> SchemaChangeRow.Attribute.Name {
        switch fact {
        case "columns": .columns
        case "unique": .unique
        default: .rule(fact)
        }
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
    /// not as a change that added every table. One of routines alone is none:
    /// it comes after a check that found nothing in the tables.
    var addsOnly: Bool {
        changed == 0 && removed == 0 && relationsRemoved == 0 && rulesChanged == 0 && (itemCount > 0 || routineCount == 0)
    }
}

/// The words of the schema history. Each line says in words whether a thing
/// was added, changed or removed, so the difference never rests on a colour,
/// and `spoken` gives VoiceOver the old and the new value in one sentence.
enum SchemaChangeText {
    static func symbol(_ kind: SchemaChangeKind) -> String {
        switch kind {
        case .added: "plus.circle"
        case .removed: "minus.circle"
        case .changed: "pencil.circle"
        }
    }

    /// What happened to the object, or its kind when only its foreign keys or
    /// rules changed.
    static func icon(of group: SchemaChangeGroup) -> String {
        if let change = group.change { return symbol(change) }
        return group.id.kind == "view" ? "rectangle.on.rectangle" : "tablecells"
    }

    /// The object's kind with what happened to it: a view is called a view.
    /// A group without a change of its own holds foreign keys or rules.
    static func caption(of group: SchemaChangeGroup) -> String {
        let isView = group.id.kind == "view"
        switch group.change {
        case .added: return isView ? L("View added") : L("Table added")
        case .changed: return isView ? L("View changed") : L("Table changed")
        case .removed: return isView ? L("View removed") : L("Table removed")
        case nil: return isView ? L("View") : L("Table")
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
        case let .column(name), let .index(name), let .foreignKey(name), let .constraint(_, name): name
        case .viewQuery, .options, .columnOrder, .earlierDefinitionGone, .unspecified: nil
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
        case (.foreignKey, .added): L("Foreign key added")
        case (.foreignKey, .changed): L("Foreign key changed")
        case (.foreignKey, .removed): L("Foreign key removed")
        case let (.constraint(part, _), kind): caption(of: part, kind)
        case (.viewQuery, _): L("Query of the view changed")
        case (.options, _): L("Options changed")
        case (.columnOrder, _): L("Column order changed")
        case (.earlierDefinitionGone, _): L("The definition before this change is no longer kept, so the difference cannot be shown.")
        case (.unspecified, _): L("The definition changed. The difference is not in its columns or indexes.")
        }
    }

    private static func caption(of part: TableRuleChange.Part, _ kind: SchemaChangeKind) -> String {
        switch (part, kind) {
        case (.primaryKey, .added): L("Primary key added")
        case (.primaryKey, .changed): L("Primary key changed")
        case (.primaryKey, .removed): L("Primary key removed")
        case (.unique, .added): L("Unique constraint added")
        case (.unique, .changed): L("Unique constraint changed")
        case (.unique, .removed): L("Unique constraint removed")
        case (.check, .added): L("Check added")
        case (.check, .changed): L("Check changed")
        case (.check, .removed): L("Check removed")
        case (_, .added): L("Constraint added")
        case (_, .changed): L("Constraint changed")
        case (_, .removed): L("Constraint removed")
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
        case let .rule(name): ruleName(name)
        }
    }

    static func ruleName(_ name: String) -> String {
        switch name {
        case "definition": L("Definition")
        case "name": L("Name")
        case "type", "exact_type": L("Type")
        case "comment": L("Comment")
        case "references": L("Refers to")
        case "on_delete": "ON DELETE"
        case "on_update": "ON UPDATE"
        case "enforced": L("Enforced")
        case "validated": L("Existing rows checked")
        case "valid": L("Used by the server")
        case "method": L("Index type")
        case "included": L("Included columns")
        case "filter": L("Condition")
        case "properties": L("Options")
        case "collation": L("Collation")
        case "generation": L("Generated")
        case "expression": L("Expression")
        case "identity": L("Identity")
        case "invisible": L("Invisible")
        case "view_text": L("View query")
        case "options": L("Options")
        case "default": L("Default")
        case "columns": L("Columns")
        case "constraints": L("Constraints")
        case "indexes": L("Indexes")
        case "foreign_keys": L("Foreign keys")
        case "checks": L("Checks")
        case "referenced_table": L("Refers to")
        case "signature": L("Parameters")
        case "language": L("Language")
        case "runs_as": RoutineWording.runsAs
        case "runs_at": RoutineWording.runsOn
        case "settings": L("Own settings")
        case "state": L("State")
        default: name.replacingOccurrences(of: "_", with: " ")
        }
    }

    static func before(_ attribute: SchemaChangeRow.Attribute) -> String { value(attribute.before, of: attribute.name) }
    static func after(_ attribute: SchemaChangeRow.Attribute) -> String { value(attribute.after, of: attribute.name) }

    static func value(_ value: SchemaChangeRow.Attribute.Value, of name: SchemaChangeRow.Attribute.Name? = nil) -> String {
        switch value {
        // A server that does not say it leaves the fact out. "None" beside
        // "no" would read as the same.
        case .none where name.map(isUnknownWhenLeftOut) == true: L("not known")
        case let .text(text): text
        case let .flag(flag): flag ? L("yes") : L("no")
        case .none: L("none")
        case .unreadable: L("not readable")
        }
    }

    private static func isUnknownWhenLeftOut(_ name: SchemaChangeRow.Attribute.Name) -> Bool {
        guard case .rule(let name) = name else { return false }
        return ["validated", "enforced", "signature", "language", "runs_as", "runs_at", "state"].contains(name)
    }

    /// The whole row as one sentence, with each old and new value.
    static func spoken(_ row: SchemaChangeRow) -> String {
        var parts = [[caption(of: row), name(of: row)].compactMap { $0 }.joined(separator: ": ")]
        parts += row.attributes.map(spoken)
        return parts.joined(separator: ". ")
    }

    static func spoken(_ attribute: SchemaChangeRow.Attribute) -> String {
        let name = Self.name(of: attribute.name)
        let before = Self.before(attribute)
        let after = Self.after(attribute)
        return L("\(name): was \(before), now \(after)")
    }

    /// What a recorded change counted, without what it has none of. The first
    /// record of a connection counts what was there, since nothing of it was
    /// added then.
    static func summary(of mark: SchemaChangeRecord, isFirstRecord: Bool = false) -> String {
        // The routines are read after the first check, so what happened to them
        // is a change also there.
        if isFirstRecord {
            var parts = [L("First recorded check: \(mark.added) objects")]
            if mark.routineCount > 0 { parts.append(routines(of: mark)) }
            return parts.joined(separator: " · ")
        }
        var changes: [String] = []
        if mark.added > 0 { changes.append(L("\(mark.added) added")) }
        if mark.changed > 0 { changes.append(L("\(mark.changed) changed")) }
        if mark.removed > 0 { changes.append(L("\(mark.removed) removed")) }
        let text = joined(changes, othersOf: mark)
        // The counts are written at the end of a check. One that the app did
        // not live to finish has none.
        return text.isEmpty ? L("Changes not counted") : text
    }

    /// What a recorded change did to one table or view: `mark` counts it alone.
    static func summary(of mark: SchemaChangeRecord, only object: SchemaObjectKey) -> String {
        let kinds: [(Int, SchemaChangeKind)] = [(mark.added, .added), (mark.changed, .changed), (mark.removed, .removed)]
        let changes = kinds.filter { $0.0 > 0 }.map { caption(of: SchemaChangeGroup(id: object, change: $0.1)) }
        return joined(changes, othersOf: mark)
    }

    /// `changes` and what else `mark` counts. A routine that is new or gone in
    /// the list may just have come into the sight of the account or left it,
    /// so all of them make one count.
    private static func joined(_ changes: [String], othersOf mark: SchemaChangeRecord) -> String {
        var parts = changes
        if mark.relationsAdded > 0 { parts.append(L("Foreign keys added: \(mark.relationsAdded)")) }
        if mark.relationsRemoved > 0 { parts.append(L("Foreign keys removed: \(mark.relationsRemoved)")) }
        if mark.rulesChanged > 0 { parts.append(L("Tables and views with changed rules: \(mark.rulesChanged)")) }
        if mark.routineCount > 0 { parts.append(routines(of: mark)) }
        return parts.joined(separator: " · ")
    }

    static func routines(of mark: SchemaChangeRecord) -> String {
        L("Changes to functions, procedures and triggers: \(mark.routineCount)")
    }
}
