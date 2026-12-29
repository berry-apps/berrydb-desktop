import BerryCore
import BerryDriverKit
import BerryStore
import Foundation

/// The chosen differences as two designs of the same tables: as the target has
/// them, and as it is to have them.
struct SchemaScriptDesigns {
    typealias Item = SchemaScriptItem
    typealias Entry = SchemaComparison.Entry

    struct Adjustment {
        /// Behind the statements of the designs, by the new names.
        var forward: SchemaScriptStep?
        /// In front of those that lead back, while the new names are there.
        var back: SchemaScriptStep?
        /// Behind them, for something that they made again.
        var restoring: SchemaScriptStep?
    }

    /// What a statement and an item can both name.
    enum Element: Hashable {
        case table(UUID)
        case column(UUID, String)
        case index(UUID, String)
        case primaryKey(UUID)
        case check(UUID, String)
        /// By its name, or else its columns. On SQLite always by its columns,
        /// since only the text of the table has its name.
        case foreignKey(UUID, String)
    }

    private(set) var original = SchemaDesign(tables: [])
    private(set) var edited = SchemaDesign(tables: [])
    /// Statements for what is no part of a design.
    private(set) var adjustments: [Adjustment] = []
    /// The removed ones. Their module makes them again, and no CREATE TABLE.
    private(set) var virtualTables: Set<TableRef> = []
    private(set) var columnsAtEnd: [Item.ID] = []
    /// Items that cannot be applied because their table is not there.
    private(set) var missing: Set<Item.ID> = []
    private var owners: [Element: Set<Item.ID>] = [:]
    /// By the id of the part of a design, as the blocked edits name it.
    private var parts: [UUID: Set<Item.ID>] = [:]
    private var ofTable: [UUID: Set<Item.ID>] = [:]
    private var tables: [TableRef: UUID] = [:]
    /// Of both sides on SQL Server, in lower case.
    private var takenNames: Set<String> = []

    private let builder: SchemaScriptBuilder
    private var engine: SchemaSnapshot.Engine { builder.engine }
    private var dialect: any SQLDialect { builder.dialect }

    /// - Parameter read: the tables of the target as they are now.
    init(_ builder: SchemaScriptBuilder, _ chosen: Set<Item.ID>, read: [SchemaObjectKey: TableDesign]) {
        self.builder = builder
        if engine == .sqlserver {
            for object in builder.comparison.entries.flatMap({ [$0.source, $0.target] }).compactMap({ $0 }) {
                takenNames.insert(object.key.name.lowercased())
                takenNames.formUnion((object.rules?.constraints ?? []).compactMap { $0.name?.lowercased() })
                takenNames.formUnion((object.rules?.foreignKeys ?? []).compactMap { $0.name?.lowercased() })
            }
            for column in read.values.flatMap(\.columns) {
                if let name = column.definition?.defaultConstraint { takenNames.insert(name.lowercased()) }
            }
        }
        let byObject = Dictionary(grouping: builder.items.filter { chosen.contains($0.id) }, by: \.id.object)
        for entry in builder.comparison.entries where !SchemaScriptLookup.isView(entry.id) {
            guard let items = byObject[entry.id] else { continue }
            switch (entry.source, entry.target) {
            case (let one?, nil): create(one, items)
            case (nil, let other?): drop(other, items)
            case (let one?, let other?):
                guard var table = read[other.key] else {
                    missing.formUnion(items.map(\.id))
                    continue
                }
                table.id = UUID()
                change(entry, one, other, table, items)
            case (nil, nil): continue
            }
        }
    }

    // MARK: - Whose statement it is

    func items(of change: SchemaChange) -> Set<Item.ID> {
        guard let table = tables[TableRef(database: change.table.database, name: change.table.name)] else { return [] }
        func own(_ elements: Element...) -> Set<Item.ID> {
            let found = elements.reduce(into: Set<Item.ID>()) { $0.formUnion(owners[$1] ?? []) }
            return found.isEmpty ? ofTable[table] ?? [] : found
        }
        return switch change {
        case .createTable, .dropTable: ofTable[table] ?? []
        case .renameTable: own(.table(table))
        case .addColumn(_, let column), .dropColumn(_, let column): own(.column(table, column.name))
        case .renameColumn(_, let from, let to): own(.column(table, from), .column(table, to))
        case .alterColumn(_, let from, let to): own(.column(table, from.name), .column(table, to.name))
        case .createIndex(_, let index), .dropIndex(_, let index): own(.index(table, index.name))
        case .renameIndex(_, let from, let to): own(.index(table, from), .index(table, to))
        case .addKey(_, let key), .dropKey(_, let key):
            key.isPrimary ? own(.primaryKey(table)) : own(.index(table, key.name ?? ""))
        case .addCheck(_, let check), .dropCheck(_, let check): own(.check(table, check.name ?? ""))
        case .renameConstraint(_, let from, let to):
            own(.index(table, from), .index(table, to), .check(table, from), .check(table, to), .primaryKey(table))
        case .addForeignKey(_, let key), .dropForeignKey(_, let key): own(.foreignKey(table, name(key.constraintName, key.pairs)))
        case .rebuildTable(_, let rebuild): rebuild.changes.reduce(into: []) { $0.formUnion(items(of: $1)) }
        }
    }

    func items(of edit: BlockedEdit, in table: UUID) -> Set<Item.ID> {
        let found: Set<Item.ID>? = switch edit.subject {
        case .table: nil
        case .column(let id), .index(let id), .foreignKey(let id), .check(let id): parts[id]
        case .primaryKey: owners[.primaryKey(table)]
        }
        if let found { return found }
        if case .usesRemovedColumn(let name) = edit.reason, let own = owners[.column(table, name)] { return own }
        return ofTable[table] ?? []
    }

    private func name(_ name: String?, _ pairs: [ForeignKeyDesign.Pair]) -> String {
        let columns = pairs.map(\.column).joined(separator: ", ")
        return engine == .sqlite ? columns : name ?? columns
    }

    private mutating func own(_ element: Element, _ item: Item.ID) { owners[element, default: []].insert(item) }

    private mutating func register(_ id: UUID, _ names: [String], _ schema: String?, _ items: [Item]) {
        for name in names { tables[TableRef(database: schema, name: name)] = id }
        ofTable[id] = Set(items.map(\.id))
    }

    // MARK: - Whole tables

    private mutating func create(_ object: SchemaSnapshot.Object, _ items: [Item]) {
        let table = builder.source.table(object)
        register(table.id, [table.name], table.database, items)
        edited.tables.append(table)
        if let item = items.first?.id, object.commentObstacle(on: builder.driver) == nil {
            adjustments.append(Adjustment(forward: commenting(nil, of: table, from: nil, to: object.comment, item)))
        }
        guard !engine.hasColumnComments else { return }
        for column in object.rules?.columns ?? [] {
            guard let comment = column.givenComment, let item = items.first?.id else { continue }
            // It goes with the table on the way back.
            adjustments.append(Adjustment(forward: commenting(column.name, of: table, from: nil, to: comment, item)))
        }
    }

    private mutating func drop(_ object: SchemaSnapshot.Object, _ items: [Item]) {
        let table = builder.target.table(object)
        register(table.id, [table.name], table.database, items)
        original.tables.append(table)
        edited.dropped.insert(table.id)
        guard let item = items.first?.id else { return }
        if let module = object.module(on: engine) {
            virtualTables.insert(table.plainRef)
            guard !TableRules.isKeptBack(module) else { return }
            let sql = "CREATE VIRTUAL TABLE \(dialect.qualifiedName(of: table.plainRef)) \(module)"
            adjustments.append(Adjustment(restoring: SchemaScriptStep(sql, [item], notes: [.tableWithoutData])))
            return
        }
        if object.commentObstacle(on: builder.driver) == nil {
            adjustments.append(Adjustment(restoring: commenting(nil, of: table, from: nil, to: object.comment, item)))
        }
        guard !engine.hasColumnComments else { return }
        for column in object.rules?.columns ?? [] {
            guard let comment = column.givenComment else { continue }
            adjustments.append(Adjustment(restoring: commenting(column.name, of: table, from: nil, to: comment, item)))
        }
    }

    // MARK: - One table

    private mutating func change(
        _ entry: Entry, _ one: SchemaSnapshot.Object, _ other: SchemaSnapshot.Object, _ read: TableDesign, _ items: [Item]
    ) {
        var now = Self.whole(read, other, builder.target)
        let facts = Dictionary((other.rules?.columns ?? []).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        // What a column needs to be made again on the way back.
        for item in items where item.id.action == .drop {
            guard case .column(let name) = item.id.part, let place = now.columns.firstIndex(where: { $0.name == name }),
                  let column = other.definition?.columns.first(where: { $0.name == name }) else { continue }
            let whole = builder.target.design(of: column, in: other.key.name, facts[name])
            now.columns[place].type = whole.type
            now.columns[place].isNullable = whole.isNullable
            now.columns[place].defaultValue = whole.defaultValue
            now.columns[place].placement = formerPlace(of: name, in: now, items)
            guard !engine.hasColumnComments, let comment = facts[name]?.givenComment else { continue }
            adjustments.append(Adjustment(restoring: commenting(name, of: now, from: nil, to: comment, item.id)))
        }
        var table = now
        register(table.id, [other.key.name, one.key.name], table.database, items)
        original.tables.append(now)
        for item in items { rename(item, in: &table) }
        for item in items { apply(item, to: &table, now, one, other) }
        for item in items { applyKeys(item, to: &table, one, other) }
        place(items, in: &table, one)
        if engine == .sqlserver { makeAgain(usersOfAltered: now, in: &table) }
        edited.tables.append(table)
        guard engine == .postgres else { return }
        // PostgreSQL drops an index with one of its columns, and the plan has
        // no statement for that.
        let kept = Set(table.indexes.map(\.id))
        let columns = Set(table.columns.map(\.id))
        for column in now.columns where !columns.contains(column.id) {
            for index in now.indexes where !kept.contains(index.id) && index.columns.contains(column.name) {
                owners[.column(table.id, column.name), default: []].formUnion(owners[.index(table.id, index.name)] ?? [])
            }
        }
    }

    /// SQL Server changes no column that an index or a check uses, but for a
    /// longer text
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-table-transact-sql).
    /// With another id they are removed before and added behind it.
    private mutating func makeAgain(usersOfAltered now: TableDesign, in table: inout TableDesign) {
        for column in now.columns {
            guard let new = table.columns.first(where: { $0.id == column.id }), let items = owners[.column(table.id, column.name)] else { continue }
            let isSame = new.type == column.type && new.isNullable == column.isNullable && new.definition?.collation == column.definition?.collation
            guard !isSame else { continue }
            for place in table.indexes.indices {
                let index = table.indexes[place]
                let isUsed = index.columns.contains(column.name) || builder.lookup.words(index.wording?.definition).contains(column.name.lowercased())
                guard isUsed, index.extras == [], index.constraint?.kind != .primaryKey, now.indexes.contains(index) else { continue }
                table.indexes[place].id = UUID()
                owners[.index(table.id, index.name), default: []].formUnion(items)
            }
            for check in table.checks ?? [] where now.checks?.contains(check) == true {
                guard builder.lookup.words(check.condition).contains(column.name.lowercased()) else { continue }
                guard let place = table.checks?.firstIndex(where: { $0.id == check.id }) else { continue }
                table.checks?[place].id = UUID()
                owners[.check(table.id, check.name), default: []].formUnion(items)
            }
        }
    }

    /// Behind the nearest column in front of it that stays, since the others
    /// come back later.
    private func formerPlace(of name: String, in table: TableDesign, _ items: [Item]) -> String? {
        guard engine.schemaIsDatabase else { return nil }
        let names = table.columns.map(\.name)
        let gone = Set(items.filter { $0.id.action == .drop }.compactMap(\.targetName))
        guard let place = names.firstIndex(of: name) else { return nil }
        let former = names[..<place].last { !gone.contains($0) }
        return former.map { "AFTER \(dialect.quoteIdentifier($0))" } ?? "FIRST"
    }

    /// The indexes and constraints that PostgreSQL drops with a column, for
    /// the way back.
    var droppedWithColumns: [SchemaChange] {
        guard engine == .postgres else { return [] }
        return original.tables.flatMap { now -> [SchemaChange] in
            guard let table = edited.tables.first(where: { $0.id == now.id }) else { return [] }
            let kept = Set(table.indexes.map(\.id))
            let columns = Set(table.columns.map(\.id))
            let gone = Set(now.columns.filter { !columns.contains($0.id) }.map(\.name))
            let indexes = now.indexes.filter { index in
                !kept.contains(index.id) && index.constraint?.kind != .primaryKey && !gone.isDisjoint(with: index.columns)
            }
            return indexes.map { Self.creation(of: $0, in: now.plainRef) }
        }
    }

    /// The indexes of the removed tables, which `dropTable` does not name.
    var indexesOfDroppedTables: [SchemaChange] {
        original.tables.filter { edited.dropped.contains($0.id) }.flatMap { table in
            table.indexes.filter { $0.constraint == nil }.map { Self.creation(of: $0, in: table.plainRef) }
        }
    }

    private static func creation(of index: IndexDesign, in table: TableRef) -> SchemaChange {
        if let constraint = index.constraint {
            var key = KeySpec(name: index.name, columns: index.columns, isClustered: constraint.isClustered)
            key.wording = constraint.wording
            return .addKey(table, key)
        }
        var spec = IndexSpec(name: index.name, columns: index.columns, isUnique: index.isUnique)
        spec.wording = index.wording
        return .createIndex(table, spec)
    }

    /// The design with the whole definition of its indexes and constraints,
    /// which the table designer names only as something it cannot keep.
    static func whole(_ read: TableDesign, _ object: SchemaSnapshot.Object, _ spelling: SchemaScriptSpelling) -> TableDesign {
        var table = read
        let rules = object.rules ?? TableRules()
        for place in table.indexes.indices {
            guard let index = rules.indexes.first(where: { $0.name == table.indexes[place].name }), index.unknown == nil else { continue }
            var said = SchemaScriptSpelling.said(of: index)
            if table.indexes[place].constraint == nil {
                table.indexes[place].wording = spelling.wording(of: index)
            } else if let constraint = rules.constraints.first(where: { $0.name == index.name }), let definition = constraint.definition {
                table.indexes[place].constraint?.wording = definition
                said.insert(tail(of: definition))
            }
            table.indexes[place].extras?.removeAll { said.contains($0) }
        }
        if let constraint = rules.constraints.first(where: { $0.kind == .primaryKey }), let definition = constraint.definition,
           spelling.engine == .postgres, table.keys?.primaryKey != nil {
            table.keys?.primaryKey?.wording = definition
            var said: Set<String> = [tail(of: definition)]
            if let index = rules.indexes.first(where: { $0.name == constraint.name }) { said.formUnion(SchemaScriptSpelling.said(of: index)) }
            table.keys?.primaryKeyExtras?.removeAll { said.contains($0) }
        }
        for place in (table.checks ?? []).indices {
            guard spelling.engine != .sqlserver, let extras = table.checks?[place].extras, !extras.isEmpty else { continue }
            table.checks?[place].attributes = extras.joined(separator: " ")
        }
        return table
    }

    /// What follows the columns of a constraint, as `takeConstraints` cuts it.
    private static func tail(of definition: String) -> String {
        guard let end = definition.lastIndex(of: ")") else { return "" }
        return definition[definition.index(after: end)...].trimmingCharacters(in: .whitespaces)
    }

    private mutating func rename(_ item: Item, in table: inout TableDesign) {
        guard item.id.action == .rename, let new = item.sourceName, let old = item.targetName else { return }
        switch item.id.part {
        case .tableName:
            table.name = new
            own(.table(table.id), item.id)
        case .columnName:
            guard let place = table.columns.firstIndex(where: { $0.name == old }) else { return }
            table.columns[place].name = new
            own(.column(table.id, old), item.id)
            own(.column(table.id, new), item.id)
            parts[table.columns[place].id, default: []].insert(item.id)
        default: return
        }
    }

    private mutating func apply(
        _ item: Item, to table: inout TableDesign, _ now: TableDesign, _ one: SchemaSnapshot.Object, _ other: SchemaSnapshot.Object
    ) {
        switch (item.id.part, item.id.action) {
        case (.column(let name), .create):
            guard let column = one.definition?.columns.first(where: { $0.name == name }) else { return }
            let facts = one.rules?.columns.first { $0.name == name }
            var new = builder.source.design(of: column, in: one.key.name, facts)
            for check in one.rules?.constraints ?? [] where builder.source.isAtColumn(check) && check.columns == [name] {
                if let own = builder.source.check(check) { new.type += " CHECK (\(own.condition))" }
            }
            if engine == .sqlserver, let value = new.defaultValue {
                var definition = ColumnDefinition(name: name, type: new.type, isNullable: new.isNullable, defaultValue: value)
                definition.defaultConstraint = defaultName(one.key.name, name)
                new.definition = definition
            }
            table.columns.append(new)
            own(.column(table.id, name), item.id)
            parts[new.id, default: []].insert(item.id)
            if !engine.hasColumnComments, let comment = facts?.givenComment {
                adjustments.append(Adjustment(forward: commenting(name, of: table, from: nil, to: comment, item.id)))
            }
        case (.column(let name), .drop):
            guard let place = table.columns.firstIndex(where: { $0.name == name }) else { return }
            parts[table.columns[place].id, default: []].insert(item.id)
            table.columns.remove(at: place)
            own(.column(table.id, name), item.id)
        case (.column(let name), .change): change(name, item, in: &table, now, one, other)
        case (.options, _): changeOptions(item, of: table, one.rules?.options ?? [], other.rules?.options ?? [])
        case (.comment, _):
            let isRestorable = other.commentObstacle(on: builder.driver) == nil
            adjustments.append(Adjustment(
                forward: commenting(nil, of: table, from: other.comment, to: one.comment, isAsRead: true, item.id),
                back: isRestorable ? commenting(nil, of: table, from: one.comment, to: other.comment, item.id) : nil
            ))
        default: return
        }
    }

    // MARK: - A changed column

    private mutating func change(
        _ name: String, _ item: Item, in table: inout TableDesign, _ now: TableDesign, _ one: SchemaSnapshot.Object, _ other: SchemaSnapshot.Object
    ) {
        guard let old = item.targetName, let was = now.columns.first(where: { $0.name == old }),
              let place = table.columns.firstIndex(where: { $0.id == was.id }),
              let entry = builder.lookup.entries[item.id.object],
              let column = one.definition?.columns.first(where: { $0.name == name }) else { return }
        for alias in [old, table.columns[place].name] { own(.column(table.id, alias), item.id) }
        parts[was.id, default: []].insert(item.id)
        if let change = entry.definition?.columnsChanged.first(where: { $0.name == name }) {
            if change.from.type != change.to.type { table.columns[place].type = builder.source.text(column.type) }
            if change.from.nullable != change.to.nullable { table.columns[place].isNullable = column.nullable }
            // The one that is there stays where the other one is kept back.
            let hasOtherDefault = change.from.defaultValue != change.to.defaultValue && !column.isDefaultKeptBack
            if hasOtherDefault {
                table.columns[place].defaultValue = column.defaultValue.map(builder.source.text)
            }
            // Another type makes the default again too.
            if hasOtherDefault || change.from.type != change.to.type {
                nameDefault(of: &table.columns[place], in: table.name)
            }
        }
        let facts = one.rules?.columns.first { $0.name == name }
        let theirs = other.rules?.columns.first { $0.name == old }
        for fact in entry.rules.filter({ $0.part == .column && $0.name == name }).flatMap(\.facts) {
            switch fact.name {
            // The one that is there stays.
            case "comment" where TableRules.isKeptBack(facts?.comment): continue
            case "collation": setCollation(facts?.collation.map(builder.source.text), of: &table.columns[place])
            case "comment" where !engine.hasColumnComments:
                let column = table.columns[place].name
                adjustments.append(Adjustment(
                    forward: commenting(column, of: table, from: theirs?.comment, to: facts?.comment, item.id),
                    back: TableRules.isKeptBack(theirs?.comment) ? nil
                        : commenting(column, of: table, from: facts?.comment, to: theirs?.comment, item.id)
                ))
            case "comment":
                let text = facts?.comment.map { "COMMENT \(dialect.plainQuotedString($0))" }
                table.columns[place].definition?.text?.set(.other("COMMENT"), to: text)
            case "on_update": table.columns[place].definition?.text?.set(.onUpdate, to: facts?.onUpdate.map { "ON UPDATE \($0)" })
            case "invisible":
                table.columns[place].definition?.text?.set(.other("INVISIBLE"), to: facts?.isInvisible == true ? "INVISIBLE" : nil)
            case "identity" where engine.hasColumnComments:
                table.columns[place].definition?.text?.set(.other("AUTO_INCREMENT"), to: facts?.identity)
            case "identity":
                guard let new = facts?.identity, let former = theirs?.identity else { continue }
                let column = table.columns[place].name
                adjustments.append(Adjustment(
                    forward: numbering(column, of: table, to: new, item.id), back: numbering(column, of: table, to: former, item.id)
                ))
            default: continue
            }
        }
    }

    /// The way back takes a default off by its name, so one that is made by
    /// the script gets a name that is known.
    private mutating func nameDefault(of column: inout ColumnDesign, in table: String) {
        guard engine == .sqlserver, column.defaultValue != nil, let read = column.definition else { return }
        guard read.defaultConstraint == nil || read.isDefaultNamedByServer else { return }
        column.definition?.defaultConstraint = defaultName(table, column.name)
        column.definition?.isDefaultNamedByServer = false
    }

    /// A name of its own: a schema has each once, and it holds 128 characters
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/databases/database-identifiers).
    private mutating func defaultName(_ table: String, _ column: String) -> String {
        var number = 1
        while true {
            let end = number == 1 ? "" : "_\(number)"
            var name = "DF_\(table)_\(column)"
            while name.utf16.count + end.utf16.count > 128 { name.removeLast() }
            if takenNames.insert((name + end).lowercased()).inserted { return name + end }
            number += 1
        }
    }

    private func setCollation(_ collation: String?, of column: inout ColumnDesign) {
        column.definition?.collation = collation
        if engine.hasColumnComments { column.definition?.text?.set(.collation, to: collation.map { "COLLATE \($0)" }) }
    }

    // MARK: - Indexes, constraints and keys

    private mutating func applyKeys(_ item: Item, to table: inout TableDesign, _ one: SchemaSnapshot.Object, _ other: SchemaSnapshot.Object) {
        switch item.id.part {
        case .index: applyIndex(item, to: &table, one)
        case .check: applyCheck(item, to: &table, one)
        case .foreignKey: applyForeignKey(item, to: &table, one)
        case .primaryKey:
            own(.primaryKey(table.id), item.id)
            let rules = one.rules
            let constraint = rules?.constraints.first { $0.kind == .primaryKey }
            let names = Set(constraint?.columns ?? [])
            for place in table.columns.indices { table.columns[place].isPrimaryKey = names.contains(table.columns[place].name) }
            guard engine != .sqlite else { return }
            let method = rules?.indexes.first { $0.name == constraint?.name }?.method
            table.keys?.primaryKey = constraint.map { builder.source.key($0, method: method, made: rules?.systemNames) }
            // The server gives no text for these, so nothing can be compared.
            if engine.schemaIsDatabase { table.keys?.primaryKey?.wording = nil }
        default: return
        }
    }

    private mutating func applyIndex(_ item: Item, to table: inout TableDesign, _ one: SchemaSnapshot.Object) {
        // Without a name where the server chooses it.
        for name in ["", item.sourceName, item.targetName].compactMap({ $0 }) { own(.index(table.id, name), item.id) }
        let place = item.targetName.flatMap { name in table.indexes.firstIndex { $0.name == name } }
        if let place { parts[table.indexes[place].id, default: []].insert(item.id) }
        guard item.id.action != .drop else {
            if let place { table.indexes.remove(at: place) }
            return
        }
        let rules = one.rules
        guard let index = rules?.indexes.first(where: { $0.name == item.sourceName }) else { return }
        let constraint = rules?.constraints.first { $0.kind == .unique && $0.name == index.name }
        var new = builder.source.design(of: index, constraint, made: rules?.systemNames)
        if let place {
            let old = table.indexes[place]
            let isSame = old.wording == new.wording && old.constraint == new.constraint && old.isUnique == new.isUnique
                && old.columns == new.columns
            // Another id makes it a new one: where the two differ only in
            // that the server does not use the old, and on SQLite, which has
            // no statement for another name.
            if !isSame || (old.name != new.name && engine != .sqlite) { new.id = old.id }
            new.extras = isSame ? old.extras : []
            table.indexes[place] = new
        } else {
            table.indexes.append(new)
        }
        parts[new.id, default: []].insert(item.id)
    }

    private mutating func applyCheck(_ item: Item, to table: inout TableDesign, _ one: SchemaSnapshot.Object) {
        for name in ["", item.sourceName, item.targetName].compactMap({ $0 }) { own(.check(table.id, name), item.id) }
        guard var checks = table.checks else { return }
        let place = item.targetName.flatMap { name in checks.firstIndex { $0.name == name } }
        if let place { parts[checks[place].id, default: []].insert(item.id) }
        let entry = builder.lookup.entries[item.id.object]
        let facts = entry?.rules.first { $0.part == .check && $0.name == (item.targetName ?? item.sourceName) }?.facts ?? []
        // MySQL and MariaDB rename no check, and a name of the server's own
        // is chosen by it.
        let isMade = item.sourceName.map { one.rules?.systemNames?.contains($0) == true } ?? true
        if item.id.action == .change, facts.allSatisfy({ $0.name == "name" }), !engine.schemaIsDatabase, !isMade, let place {
            checks[place].name = item.sourceName ?? ""
            table.checks = checks
            return
        }
        if let place { checks.remove(at: place) }
        if item.id.action != .drop, let constraint = one.rules?.constraints.first(where: { $0.kind == .check && $0.name == item.sourceName }),
           let check = builder.source.check(constraint, made: one.rules?.systemNames) {
            checks.append(check)
            parts[check.id, default: []].insert(item.id)
        }
        table.checks = checks
    }

    /// One that changed is removed and added, since no engine changes a key.
    /// SQLite tells no name of a key and not whether it is deferred, which
    /// only the text of the table has. With the id of the old one these stay.
    private mutating func applyForeignKey(_ item: Item, to table: inout TableDesign, _ one: SchemaSnapshot.Object) {
        let lookup = builder.lookup
        guard case .foreignKey(let relation) = item.id.part, let entry = lookup.entries[item.id.object],
              let change = entry.rules.first(where: { $0.part == .foreignKey && ($0.relation ?? $0.name ?? "") == relation }) else { return }
        var replaced: UUID?
        if item.id.action != .create {
            let known = lookup.foreignKey(of: change, named: item.targetName, in: entry, .target)
            let place = table.foreignKeys.firstIndex { key in
                item.targetName.map { key.constraintName == $0 } ?? known.map { isSame(key, $0) } ?? false
            }
            guard let place else { return }
            let old = table.foreignKeys.remove(at: place)
            if engine == .sqlite { replaced = old.id }
            parts[old.id, default: []].insert(item.id)
            own(.foreignKey(table.id, name(old.constraintName, old.pairs)), item.id)
        }
        guard item.id.action != .drop, let key = lookup.foreignKey(of: change, named: item.sourceName, in: entry, .source) else { return }
        var new = builder.source.foreignKey(key, made: one.rules?.systemNames)
        if let replaced { new.id = replaced }
        table.foreignKeys.append(new)
        parts[new.id, default: []].insert(item.id)
        own(.foreignKey(table.id, name(new.constraintName, new.pairs)), item.id)
        guard engine == .sqlite else { return }
        // The copy of a table is written before its columns are renamed.
        let former = Dictionary(lookup.renamedColumns(of: entry).map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        for place in new.pairs.indices { new.pairs[place].column = former[new.pairs[place].column] ?? new.pairs[place].column }
        own(.foreignKey(table.id, name(nil, new.pairs)), item.id)
    }

    /// Whether both are one key of the target, which was read as a design and
    /// as rules. The columns of the parent can be unknown.
    private func isSame(_ design: ForeignKeyDesign, _ key: TableRules.ForeignKey) -> Bool {
        let folded = builder.lookup.folded
        guard design.pairs.map(\.column) == key.columns, folded(design.referencedTable) == folded(key.referencedTable ?? "") else { return false }
        let columns = design.pairs.map(\.referencedColumn)
        return columns.contains("") || key.referencedColumns.isEmpty || columns.map(folded) == key.referencedColumns.map(folded)
    }

    // MARK: - Order of new columns

    /// MySQL and MariaDB take a place for a new column. Elsewhere it is the
    /// last one, which is then another order than that of the source.
    private mutating func place(_ items: [Item], in table: inout TableDesign, _ one: SchemaSnapshot.Object) {
        let order = (one.definition?.columns ?? []).map(\.name)
        let new = Set(items.compactMap { item -> String? in
            guard case .column(let name) = item.id.part, item.id.action == .create else { return nil }
            return name
        })
        var isBeforeOthers = false
        let there = Set(table.columns.map(\.name))
        for name in order.reversed() where there.contains(name) {
            if !new.contains(name) { isBeforeOthers = true } else if isBeforeOthers {
                guard engine.schemaIsDatabase else {
                    columnsAtEnd += items.filter { $0.id.part == .column(name) && $0.id.action == .create }.map(\.id)
                    continue
                }
                let former = order.prefix { $0 != name }.last { there.contains($0) }
                guard let place = table.columns.firstIndex(where: { $0.name == name }) else { continue }
                table.columns[place].placement = former.map { "AFTER \(dialect.quoteIdentifier($0))" } ?? "FIRST"
            }
        }
        guard engine.schemaIsDatabase else { return }
        // Each stands behind one that has to be there already.
        let added = table.columns.filter { new.contains($0.name) }
        table.columns.removeAll { new.contains($0.name) }
        table.columns += order.compactMap { name in added.first { $0.name == name } }
    }

    // MARK: - What no design has

    /// - Parameter column: nil for the table itself.
    private func commenting(
        _ column: String?, of table: TableDesign, from old: String?, to new: String?, isAsRead: Bool = false, _ item: Item.ID
    ) -> SchemaScriptStep? {
        let edit = CommentEdit(object: table.plainRef, kind: .table, column: column, old: old, new: new)
        return builder.commentStep(edit, isAsRead: isAsRead, [item])
    }

    /// Whether PostgreSQL takes a value for an identity column from an INSERT.
    private func numbering(_ column: String, of table: TableDesign, to identity: String, _ item: Item.ID) -> SchemaScriptStep {
        let kind = identity.replacingOccurrences(of: " AS IDENTITY", with: "")
        let sql = "ALTER TABLE \(dialect.qualifiedName(of: table.plainRef)) ALTER COLUMN \(dialect.quoteIdentifier(column)) SET \(kind)"
        return SchemaScriptStep(sql, [item])
    }

    private mutating func changeOptions(_ item: Item, of table: TableDesign, _ wanted: [String], _ now: [String]) {
        func statement(_ options: [String]) -> String {
            let alter = "ALTER TABLE \(dialect.qualifiedName(of: table.plainRef)) "
            guard engine == .postgres else { return alter + (options.first { $0.hasPrefix("ENGINE = ") } ?? "ENGINE = InnoDB") }
            return alter + (options.contains("UNLOGGED") ? "SET UNLOGGED" : "SET LOGGED")
        }
        adjustments.append(Adjustment(
            forward: SchemaScriptStep(statement(wanted), [item.id], risks: [.tableRewritten]),
            back: SchemaScriptStep(statement(now), [item.id], risks: [.tableRewritten])
        ))
    }
}

extension SchemaSnapshot.Object {
    /// Of a virtual table on SQLite: all that follows its name in the
    /// statement that made it, `USING fts5(body)`, or a text with a mark. No
    /// other option of a table there can hold a text.
    func module(on engine: SchemaSnapshot.Engine) -> String? {
        guard engine == .sqlite else { return nil }
        return rules?.options?.first { $0.uppercased().hasPrefix("USING") || TableRules.isKeptBack($0) }
    }

    /// Its own comment. Nil for none, which no server keeps apart from an
    /// empty one but SQL Server, and for one that is not known.
    var comment: String? { rules?.comment.flatMap { $0.isEmpty ? nil : $0 } }

    var commentKind: CommentEdit.Kind {
        guard SchemaScriptLookup.isView(key) else { return .table }
        return rules?.options?.contains("MATERIALIZED") == true ? .materializedView : .view
    }

    /// Why its comment cannot be written as it was read.
    func commentObstacle(on driver: DriverID) -> SchemaScriptObstacle? {
        guard let comment else { return nil }
        if TableRules.isKeptBack(comment) { return .password }
        let place = TableRef(database: key.database, name: key.name)
        // As the old text first: one that was cut off is also a long one.
        for (old, new) in [(comment, nil), (nil, comment)] as [(String?, String?)] {
            switch CommentEdit(object: place, kind: commentKind, old: old, new: new).obstacle(on: driver) {
            case nil: continue
            case .cutOff?: return .notRead(key.name)
            case .notOnThisServer?, .notForViews?, .tooLong?, .characterNotSupported?, .memoryOptimized?, .notFound?, .notRead?, .column?,
                 .notOwner?, .missingPrivilege?: return .noStatement
            }
        }
        return nil
    }
}
