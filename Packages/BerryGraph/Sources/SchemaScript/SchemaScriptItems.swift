import BerryCore
import BerryDriverKit
import BerryStore

/// Lists the differences of a comparison as items, with what each needs and
/// why one cannot be written.
struct SchemaScriptItems {
    typealias Item = SchemaScriptItem
    typealias Entry = SchemaComparison.Entry
    typealias Name = SchemaScriptLookup.Name

    let lookup: SchemaScriptLookup
    let engine: SchemaSnapshot.Engine
    let source: SchemaScriptSpelling
    /// Whether something that the source does not list can be there.
    let hidesObjects: Bool
    /// The schemas each side was read with, or nil for all.
    let covered: (source: [String]?, target: [String]?)
    let ignored: Set<SchemaComparison.Ignorable>
    /// Whether the source is a past version.
    let isPast: Bool

    func items() -> [Item] {
        var items: [Item] = []
        for entry in lookup.comparison.entries { items += self.items(entry) }
        let renames = Set(lookup.comparison.entries.flatMap(openRenames))
        for place in items.indices { items[place].mayBeRename = renames.contains(items[place].id) }
        let known = Set(items.map(\.id))
        for place in items.indices { items[place].needs = needs(of: items[place]).intersection(known).subtracting([items[place].id]) }
        // What needs something that cannot be written cannot be written
        // either.
        var isChanging = true
        while isChanging {
            isChanging = false
            let refused = Set(items.filter { $0.obstacle != nil }.map(\.id))
            for place in items.indices where items[place].obstacle == nil && !items[place].needs.isDisjoint(with: refused) {
                guard let first = items.first(where: { refused.contains($0.id) && items[place].needs.contains($0.id) }) else { continue }
                items[place].obstacle = .needs(first.id)
                isChanging = true
            }
        }
        return items
    }

    /// What is made and what is removed where a rename would do both.
    private func openRenames(_ entry: Entry) -> [Item.ID] {
        entry.suggestions.flatMap { rename -> [Item.ID] in
            if let column = rename.column { return [id(entry, .column(column), .create), id(entry, .column(rename.target), .drop)] }
            let pair = lookup.comparison.schemaPair
            let schema = rename.schema == pair?.source ? pair?.target ?? rename.schema : rename.schema
            let other = lookup.byTarget[Name(schema: schema, name: rename.target)]
            return [id(entry, .object, .create)] + (other.map { [id($0, .object, .drop)] } ?? [])
        }
    }

    private func id(_ entry: Entry, _ part: Item.Part, _ action: Item.Action) -> Item.ID { .init(object: entry.id, part: part, action: action) }

    private func items(_ entry: Entry) -> [Item] {
        let isView = SchemaScriptLookup.isView(entry.id)
        guard let one = entry.source else {
            guard let other = entry.target else { return [] }
            var item = Item(id(entry, .object, .drop), target: other.key.name, obstacle: removal(of: other))
            if !isView { item.unrestored = obstacle(ofTable: other) }
            return [item]
        }
        guard let other = entry.target else {
            var refusal = notCovered(one, by: .target) ?? (isView ? obstacle(ofView: one) : obstacle(ofTable: one))
            if refusal == nil, one.definition?.columns.contains(where: { hasUnsureDefault($0) || hasUnsureType($0) }) == true { refusal = .notRecorded }
            return [Item(id(entry, .object, .create), source: one.key.name, obstacle: refusal)]
        }
        if isView {
            guard entry.definition != nil || !entry.rules.isEmpty else { return [] }
            let refusal = obstacle(ofView: one) ?? obstacle(ofView: other)
            return [Item(id(entry, .object, .change), source: one.key.name, target: other.key.name, obstacle: refusal)]
        }
        var items: [Item] = names(entry, one, other)
        items += columns(entry, one, other)
        items += parts(entry, one, other)
        let isRecorded = one.unrecorded.isEmpty
        guard one.rules == nil || other.rules == nil || !isRecorded else { return items }
        return items.map { item in
            var item = item
            item.obstacle = isRecorded ? .notRead(nil) : .notRecorded
            return item
        }
    }

    // MARK: - Whole objects

    private func removal(of object: SchemaSnapshot.Object) -> SchemaScriptObstacle? {
        if let missing = notCovered(object, by: .source) { return missing }
        if hidesObjects { return .sourceHides }
        // The way back could not make it again.
        guard object.definition != nil else { return .notRead(nil) }
        if let options = object.rules?.options {
            if options.contains("MATERIALIZED") { return .materializedView }
            if options.contains(where: Self.isPartitioning) { return .partitioned }
            if let versioned = options.first(where: Self.isVersioning) { return .option(versioned) }
        }
        if SchemaScriptLookup.isView(object.key) { return nil }
        // A key that nobody read can refer to it all the same.
        let unread = lookup.comparison.entries.first { entry in
            guard let other = entry.target, other.key != object.key, !SchemaScriptLookup.isView(other.key) else { return false }
            return other.rules == nil || entry.source.map { $0.rules == nil } == true
        }
        if let name = unread?.target?.key.name { return .notRead(name) }
        return keeper(of: object.key).map { .stillReferenced($0) }
    }

    /// A table of the target whose key to `table` is no difference. With
    /// ON DELETE CASCADE its rows would go with the table.
    private func keeper(of table: SchemaObjectKey) -> String? {
        for entry in lookup.comparison.entries where entry.source != nil {
            guard let object = entry.target, object.key != table else { continue }
            let keys = (object.rules?.foreignKeys ?? []).filter { lookup.refers($0, of: object, to: table) }
            if keys.contains(where: { items(about: $0, of: entry).isEmpty }) { return object.key.name }
        }
        return nil
    }

    /// An object of one side is missing on `side` because that one was read
    /// without its schema. This says nothing about whether it is there.
    private func notCovered(_ object: SchemaSnapshot.Object, by side: SchemaComparison.Side) -> SchemaScriptObstacle? {
        guard let schemas = side == .source ? covered.source : covered.target, let own = object.key.database else { return nil }
        var name = own
        if let pair = lookup.comparison.schemaPair {
            if side == .source, own == pair.target { name = pair.source }
            if side == .target, own == pair.source { name = pair.target }
        }
        return schemas.contains { lookup.folded($0) == lookup.folded(name) } ? nil : .schemaNotRead(side, name)
    }

    /// `ON [scheme] ([column])` on SQL Server.
    static func isPartitioning(_ option: String) -> Bool { option.hasPrefix("PARTITION BY") || option.hasPrefix("ON [") }

    private static func isVersioning(_ option: String) -> Bool { option.hasPrefix("SYSTEM_VERSIONING") }

    private func obstacle(ofView object: SchemaSnapshot.Object) -> SchemaScriptObstacle? {
        if !object.unrecorded.isEmpty { return .notRecorded }
        if object.rules?.options?.contains("MATERIALIZED") == true { return .materializedView }
        guard let text = object.rules?.viewText else { return .notRead(nil) }
        if engine == .sqlserver, object.definition?.indexes.isEmpty == false { return .indexedView }
        return isMasked(text) ? .password : nil
    }

    private func isMasked(_ text: String?) -> Bool { text?.contains(SQLSecretRedactor.mask) == true }

    private func obstacle(ofTable object: SchemaSnapshot.Object) -> SchemaScriptObstacle? {
        if !object.unrecorded.isEmpty { return .notRecorded }
        guard let definition = object.definition, let rules = object.rules, rules.unknown == nil else { return .notRead(nil) }
        // The rows a policy hides would be there for everybody, and a table
        // without its partitions would be a plain one.
        let option = rules.options?.first { option in
            option.contains("ROW LEVEL SECURITY") || Self.isVersioning(option) || Self.isPartitioning(option) || option.hasPrefix("USING")
        }
        if let option { return .option(option) }
        for column in definition.columns {
            if let found = obstacle(of: column, in: object, isNewTable: true) { return found }
        }
        for constraint in rules.constraints { if let found = obstacle(of: constraint) { return found } }
        for index in rules.indexes { if let found = obstacle(of: index) { return found } }
        for key in rules.foreignKeys { if let found = obstacle(of: key) { return found } }
        return nil
    }

    // MARK: - Names and columns

    private func names(_ entry: Entry, _ one: SchemaSnapshot.Object, _ other: SchemaSnapshot.Object) -> [Item] {
        guard let name = entry.targetName, counts(one.key.name, name) else { return [] }
        return [Item(id(entry, .tableName, .rename), source: one.key.name, target: name)]
    }

    private func counts(_ one: String, _ other: String) -> Bool {
        !ignored.contains(.nameCase) || engine.folded(one) != engine.folded(other)
    }

    private func columns(_ entry: Entry, _ one: SchemaSnapshot.Object, _ other: SchemaSnapshot.Object) -> [Item] {
        let renamed = lookup.renamedColumns(of: entry).filter { counts($0.key, $0.value) }
        var items = renamed.sorted { $0.key < $1.key }.map { target, source in
            Item(id(entry, .columnName(source), .rename), source: source, target: target)
        }
        let definition = entry.definition
        for name in definition?.columnsRemoved ?? [] {
            let column = one.definition?.columns.first { $0.name == name }
            var refusal = column.map { obstacle(of: $0, in: one, isNewTable: false) } ?? .notRead(name)
            if refusal == nil, let column, hasUnsureDefault(column) || hasUnsureType(column) { refusal = .notRecorded }
            items.append(Item(id(entry, .column(name), .create), source: name, obstacle: refusal))
        }
        for name in definition?.columnsAdded ?? [] {
            var item = Item(id(entry, .column(name), .drop), target: name, obstacle: hidesParts ? .sourceHides : nil)
            let column = other.definition?.columns.first { $0.name == name }
            item.unrestored = column.map { obstacle(of: $0, in: other, isNewTable: false) } ?? .notRead(name)
            items.append(item)
        }
        let targetNames = Dictionary(lookup.renamedColumns(of: entry).map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let whole = Set((definition?.columnsRemoved ?? []) + (definition?.columnsAdded ?? []))
        let ruled = entry.rules.filter { change in
            change.part == .column && !whole.contains(change.name ?? "") && change.facts.contains { $0.name != "name" }
        }
        var changed = (definition?.columnsChanged ?? []).map(\.name)
        changed += ruled.compactMap(\.name).filter { !changed.contains($0) }
        for name in changed {
            let change = definition?.columnsChanged.first { $0.name == name }
            let refusal = obstacle(ofChange: name, change, ruled.first { $0.name == name }?.facts ?? [], in: one)
            items.append(Item(id(entry, .column(name), .change), source: name, target: targetNames[name] ?? name, obstacle: refusal))
        }
        if definition?.columnsReordered == true { items.append(Item(id(entry, .columnOrder, .change), obstacle: .columnOrder)) }
        return items
    }

    /// MySQL and MariaDB leave out the columns, too, that an account has no
    /// right to.
    private var hidesParts: Bool { hidesObjects && engine.schemaIsDatabase }

    private func obstacle(of column: SchemaDefinition.Column, in object: SchemaSnapshot.Object, isNewTable: Bool) -> SchemaScriptObstacle? {
        let facts = object.rules?.columns.first { $0.name == column.name }
        if facts?.unknown != nil { return .notRead(column.name) }
        if isMasked(column.defaultValue) || isMasked(facts?.expression) { return .password }
        if let sequence = source.sequence(of: column, in: object.key.name), sequence.serial == nil { return .sequence(sequence.name) }
        guard engine == .sqlite else { return nil }
        // https://www.sqlite.org/gencol.html#limitations
        if facts?.expression != nil { return !isNewTable && facts?.generation == .stored ? .tableOfFile : nil }
        let value = column.defaultValue.flatMap { source.written(default: $0) }
        if value == nil, column.defaultValue != nil { return .notRead(column.name) }
        guard !isNewTable else { return nil }
        guard let value, value.uppercased() != "NULL" else { return column.nullable ? nil : .requiredColumn }
        return SchemaScriptSpelling.isConstant(value) ? nil : .defaultWorkedOut
    }

    /// Whether a default of the source can be a text or an expression.
    ///
    /// `information_schema` of MySQL gives the text `uuid()` and the
    /// expression `(uuid())` alike, and tells them apart in another column
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-columns-table.html).
    /// The history keeps the default alone. A number, the bits of a BIT and
    /// CURRENT_TIMESTAMP of a date are the same either way.
    private func hasUnsureDefault(_ column: SchemaDefinition.Column) -> Bool {
        guard isPast, engine == .mysql, let value = column.defaultValue else { return false }
        let type = column.type.lowercased()
        func isOne(of names: [String]) -> Bool { names.contains { type.hasPrefix($0) } }
        if isOne(of: ["datetime", "timestamp"]) { return !value.uppercased().hasPrefix("CURRENT_TIMESTAMP") }
        if isOne(of: ["bit"]) { return !value.hasPrefix("b'") }
        let numbers = ["tinyint", "smallint", "mediumint", "int", "bigint", "decimal", "numeric", "float", "double", "year"]
        return !isOne(of: numbers) || !value.allSatisfy { "0123456789.+-eE".contains($0) }
    }

    /// Whether the type can be another one where the script is run.
    ///
    /// The history of PostgreSQL has a type as `format_type` gave it under the
    /// search path of the account: `status` for `app.status`
    /// (https://github.com/postgres/postgres/blob/master/src/backend/utils/adt/format_type.c).
    private func hasUnsureType(_ column: SchemaDefinition.Column) -> Bool {
        guard isPast, engine == .postgres else { return false }
        let words = CatalogToken.all(in: column.type)
        guard let first = words.first, words.count < 2 || words[1].text != "." else { return false }
        return first.kind == .quotedName || !ColumnTypeRules.isBuiltIn(column.type)
    }

    private func obstacle(
        ofChange name: String, _ change: SchemaDefinitionDiff.ColumnChange?, _ facts: [TableRuleChange.Fact], in object: SchemaSnapshot.Object
    ) -> SchemaScriptObstacle? {
        let own = object.rules?.columns.first { $0.name == name }
        if own?.unknown != nil || facts.contains(where: { $0.isUnreadable == true }) { return .notRead(name) }
        if facts.contains(where: { ["generation", "expression", "type"].contains($0.name) }) { return .generatedColumn }
        if let identity = facts.first(where: { $0.name == "identity" }), !engine.hasColumnComments {
            guard engine == .postgres, identity.before != nil, identity.after != nil else { return .identity }
        }
        if engine == .sqlite, facts.contains(where: { $0.name == "collation" }) { return .tableOfFile }
        guard let change, let column = object.definition?.columns.first(where: { $0.name == name }) else { return nil }
        if change.from.type != change.to.type, hasUnsureType(column) { return .notRecorded }
        guard change.from.defaultValue != change.to.defaultValue else { return nil }
        if isMasked(column.defaultValue) { return .password }
        if hasUnsureDefault(column) { return .notRecorded }
        return source.sequence(of: column, in: object.key.name).map { .sequence($0.name) }
    }

    // MARK: - Constraints, indexes and keys

    private func parts(_ entry: Entry, _ one: SchemaSnapshot.Object, _ other: SchemaSnapshot.Object) -> [Item] {
        var items: [Item] = []
        let newColumns = Set(entry.definition?.columnsRemoved ?? [])
        for change in entry.rules {
            let before = change.facts.first { $0.name == "name" }?.before
            let old = change.kind == .added ? nil : before ?? change.name
            let new = change.kind == .removed ? nil : change.name
            let action: Item.Action = switch change.kind {
            case .added: .drop
            case .removed: .create
            case .changed: .change
            }
            let name = new ?? old ?? ""
            let part: Item.Part
            var refusal: SchemaScriptObstacle?
            switch change.part {
            case .column, .viewQuery: continue
            case .table:
                // The name in another case is an item of its own.
                guard change.facts.contains(where: { $0.name == "options" }) else { continue }
                part = .options
                refusal = obstacle(ofOptions: one.rules?.options ?? [], other.rules?.options ?? [])
            case .primaryKey:
                part = .primaryKey
                if let constraint = one.rules?.constraints.first(where: { $0.kind == .primaryKey }) { refusal = obstacle(of: constraint) }
            case .exclusion:
                part = .exclusion(name)
                refusal = .exclusion
            case .check:
                part = .check(name)
                let constraint = one.rules?.constraints.first { $0.kind == .check && $0.name == old }
                if let constraint, source.isAtColumn(constraint) {
                    // It comes with its column.
                    if let column = constraint.columns?.first, newColumns.contains(column) { continue }
                    refusal = .columnCheck
                }
                if refusal == nil { refusal = missing(old, constraint) }
                if refusal == nil, let constraint, old != nil { refusal = obstacle(of: constraint) }
                if engine == .sqlite { refusal = .tableOfFile }
            case .unique, .index:
                part = .index(name)
                let index = one.rules?.indexes.first { $0.name == old }
                refusal = missing(old, index)
                if let index, old != nil { refusal = obstacle(of: index) }
                let isWritten = one.rules?.constraints.contains { $0.kind == .unique && $0.name == old } == true
                    || other.rules?.constraints.contains { $0.kind == .unique && $0.name == new } == true
                if engine == .sqlite, change.part == .unique || isWritten { refusal = .tableOfFile }
            case .foreignKey:
                part = .foreignKey(change.relation ?? name)
                let key = lookup.foreignKey(of: change, named: old, in: entry, .source)
                if let key { refusal = obstacle(of: key) } else if change.kind != .added { refusal = .notRead(old) }
            }
            if change.kind == .added, hidesParts { refusal = .sourceHides }
            if refusal == nil, change.facts.contains(where: { $0.isUnreadable == true }) { refusal = .notRead(name) }
            let own = Item(id(entry, part, action), source: old, target: new, obstacle: refusal)
            // A unique constraint and its index can both be listed.
            guard let known = items.firstIndex(where: { $0.id.part == part }) else {
                items.append(own)
                continue
            }
            let first = items[known]
            guard first.id.action != action else {
                items[known].obstacle = first.obstacle ?? refusal
                continue
            }
            items[known] = Item(
                id(entry, part, .change), source: first.sourceName ?? old, target: first.targetName ?? new, obstacle: first.obstacle ?? refusal
            )
        }
        return items
    }

    /// With the names of constraints ignored, one is not found by its name.
    private func missing<T>(_ name: String?, _ value: T?) -> SchemaScriptObstacle? { name != nil && value == nil ? .notRead(name) : nil }


    private func obstacle(ofOptions one: [String], _ other: [String]) -> SchemaScriptObstacle? {
        let differing = Set(one).symmetricDifference(other).sorted()
        let isWritten: (String) -> Bool = switch engine {
        case .postgres: { $0 == "UNLOGGED" }
        case .mysql, .mariadb: { $0.hasPrefix("ENGINE = ") }
        case .sqlserver, .sqlite: { _ in false }
        }
        return differing.first { !isWritten($0) }.map { .option($0) }
    }

    private func obstacle(of constraint: TableRules.Constraint) -> SchemaScriptObstacle? {
        if constraint.unknown != nil { return .notRead(constraint.name) }
        if isMasked(constraint.definition) { return .password }
        if constraint.kind == .check, constraint.definition == nil { return .notRead(constraint.name) }
        let isOff = constraint.isEnforced == false || constraint.isValidated == false
        return isOff && engine == .sqlserver ? .notEnforced : nil
    }

    private func obstacle(of index: TableRules.Index) -> SchemaScriptObstacle? {
        if index.unknown != nil { return .notRead(index.name) }
        if index.isValid == false { return .unfinishedIndex }
        if isMasked(index.filter) || index.parts.contains(where: { isMasked($0.text) }) { return .password }
        guard engine == .sqlserver, let method = index.method?.uppercased() else { return nil }
        return method == "CLUSTERED" || method == "NONCLUSTERED" ? nil : .option(method)
    }

    private func obstacle(of key: TableRules.ForeignKey) -> SchemaScriptObstacle? {
        guard key.referencedTable != nil, key.columns.count == key.referencedColumns.count, let onDelete = key.onDelete, key.onUpdate != nil else {
            return .notRead(key.name ?? key.columns.joined(separator: ", "))
        }
        if ForeignKeyAction(rawValue: onDelete) == nil { return .option("ON DELETE \(onDelete)") }
        let isOff = key.isEnforced == false || (key.isValidated == false && engine != .postgres)
        return isOff && engine != .sqlite ? .notEnforced : nil
    }
}
