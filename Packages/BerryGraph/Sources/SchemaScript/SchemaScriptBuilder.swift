import BerryCore
import BerryDriverKit
import BerryStore

/// Turns differences of a comparison into statements for the target.
///
/// The statements for tables come from `TableAlteration`, as those of the
/// table designer do: its plan has the order, the emitters the spelling. Here
/// is only what brings a difference into a design, and the views.
public struct SchemaScriptBuilder: Sendable {
    public typealias Item = SchemaScriptItem

    /// In the order of the comparison.
    public let items: [Item]
    public let driver: DriverID
    let comparison: SchemaComparison
    let engine: SchemaSnapshot.Engine
    let dialect: any SQLDialect
    /// Writes what comes from the source, and what the target has.
    let source: SchemaScriptSpelling
    let target: SchemaScriptSpelling
    let lookup: SchemaScriptLookup
    let meaning: SchemaScriptMeaning
    /// What the query of a view in the source needs in the target, by the
    /// entry of the view.
    let viewNeeds: [SchemaObjectKey: Set<Item.ID>]
    private let needs: [Item.ID: Set<Item.ID>]
    /// Where each item stands in `items`.
    let places: [Item.ID: Int]
    /// What a script holds before anybody chose something: all that can be
    /// written and deletes no data, alone and with what it needs.
    public let usual: Set<Item.ID>

    public init(
        comparison: SchemaComparison, source: SchemaSnapshot, target: SchemaSnapshot, ignored: Set<SchemaComparison.Ignorable> = [],
        driver: DriverID, dialect: any SQLDialect
    ) {
        let comparison = comparison.withWhole(target)
        self.comparison = comparison
        self.driver = driver
        engine = target.engine
        // The server prints a text inside an expression with a backslash in
        // front of each backslash and quote, whatever the sql_mode is
        // (`Item_string::print` in
        // https://github.com/mysql/mysql-server/blob/mysql-8.4.3/sql/item.cc
        // and https://github.com/MariaDB/server/blob/11.8/sql/item.cc), so
        // the script is written in that form alone and sets the mode itself.
        let dialect = target.engine.readsBackslashes ? dialect.adjustedForQuotingSettings(.text("")) : dialect
        self.dialect = dialect
        self.source = SchemaScriptSpelling(
            engine: engine, dialect: dialect, own: comparison.spelling.source, schema: comparison.schemaPair?.target,
            database: target.facts?.database
        )
        self.target = SchemaScriptSpelling(engine: engine, dialect: dialect)
        lookup = SchemaScriptLookup(comparison)
        meaning = SchemaScriptMeaning(target: target)
        let reader = SchemaScriptItems(
            lookup: lookup, engine: engine, driver: driver, source: self.source, meaning: meaning,
            hidesObjects: source.engine.hidesObjectsWithoutRights && source.facts?.seesEverything != true,
            covered: (source: source.limitedTo, target: target.limitedTo), ignored: ignored, isPast: source.origin == .history
        )
        let items = reader.items()
        let known = Set(items.map(\.id))
        var viewNeeds: [SchemaObjectKey: Set<Item.ID>] = [:]
        for entry in comparison.entries where SchemaScriptLookup.isView(entry.id) {
            guard let view = entry.source else { continue }
            viewNeeds[entry.id] = reader.usedByView(view).intersection(known)
        }
        self.viewNeeds = viewNeeds
        self.items = items
        let needs = Dictionary(items.map { ($0.id, $0.needs) }, uniquingKeysWith: { first, _ in first })
        self.needs = needs
        places = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        let harmless = Set(items.filter { $0.obstacle == nil && !$0.deletesData }.map(\.id))
        usual = harmless.filter { DependencyOrder.closure(of: [$0], needs: needs).isSubset(of: harmless) }
    }

    // MARK: - Choosing

    /// Those that delete data, or need one that does, and that nobody gets
    /// without asking.
    public var unasked: [Item] { items.filter { $0.obstacle == nil && !usual.contains($0.id) } }

    /// Nil where nothing changes, or the server has no such comment.
    ///
    /// - Parameter isAsRead: whether the old comment is the one that was read
    ///   of the target, and not what a statement before this one left.
    func commentStep(_ edit: CommentEdit, isAsRead: Bool, _ items: Set<Item.ID>) -> SchemaScriptStep? {
        guard edit.old != edit.new else { return nil }
        return edit.statement(dialect: dialect, driver: driver, oldMayBeEmpty: isAsRead).map { SchemaScriptStep($0, items) }
    }

    public func item(_ id: Item.ID) -> Item? { places[id].map { items[$0] } }

    func closure(of ids: Set<Item.ID>) -> Set<Item.ID> { DependencyOrder.closure(of: ids, needs: needs) }

    /// `chosen` with `id` and all it needs. When one of those deletes data and
    /// is not chosen yet, nothing is added and they are given back.
    public func adding(_ id: Item.ID, to chosen: Set<Item.ID>) -> (chosen: Set<Item.ID>, missing: [Item]) {
        let wanted = closure(of: [id]).subtracting(chosen)
        let missing = items.filter { wanted.contains($0.id) && $0.id != id && $0.deletesData }
        return missing.isEmpty ? (chosen.union(wanted), []) : (chosen, missing)
    }

    /// `chosen` without `id` and all that needs it.
    public func removing(_ id: Item.ID, from chosen: Set<Item.ID>) -> Set<Item.ID> {
        chosen.filter { !DependencyOrder.closure(of: [$0], needs: needs).contains(id) }
    }

    /// The tables of the target that a script for `chosen` changes, as they
    /// have to be read again before it is written.
    public func tables(for chosen: Set<Item.ID>) -> [SchemaObjectKey] {
        let objects = Set(chosen.filter { $0.part != .object && !SchemaScriptLookup.isView($0.object) }.map(\.object))
        return comparison.entries.filter { objects.contains($0.id) }.compactMap { $0.target?.key }
    }

    /// Every object of the target that a script for `chosen` depends on: the
    /// tables, the views that can have to be made again, and the names that a
    /// new object takes.
    public func watched(by chosen: Set<Item.ID>) -> Set<SchemaObjectKey> {
        let objects = Set(chosen.map(\.object))
        let entries = comparison.entries.filter { objects.contains($0.id) }
        let names = Set(entries.compactMap { $0.target?.key })
        let new = entries.filter { $0.target == nil }.compactMap(\.source?.key).map { key in
            SchemaObjectKey(database: source.schema(key.database) ?? key.database, name: key.name, kind: key.kind)
        }
        return names.union(lookup.views(using: names).map(\.key)).union(new)
    }

    /// The names to read for `isCurrent`, or nil for every table and view.
    public func reading(for chosen: Set<Item.ID>) -> Set<SchemaObjectKey>? {
        tablesWithRows(removedBy: chosen).isEmpty ? watched(by: chosen) : nil
    }

    /// The tables that go although a key of another table can refer to them.
    /// SQLite then deletes the rows of that table or sets them to NULL, as the
    /// key says (https://www.sqlite.org/foreignkeys.html#fk_schemacommands).
    /// The other engines refuse the statement.
    private func tablesWithRows(removedBy chosen: Set<Item.ID>) -> [SchemaObjectKey] {
        guard engine == .sqlite else { return [] }
        let removed = Set(chosen.filter { $0.part == .object && $0.action == .drop }.map(\.object))
        return comparison.entries.filter { removed.contains($0.id) }.compactMap { $0.target?.key }.filter { !SchemaScriptLookup.isView($0) }
    }

    /// Whether the target still is what it was when it was compared.
    /// - Parameter objects: what has a name of `reading(for:)` now.
    public func isCurrent(_ objects: [SchemaSnapshot.Object], for chosen: Set<Item.ID>) -> Bool {
        let names = watched(by: chosen)
        let removed = tablesWithRows(removedBy: chosen)
        func canRefer(_ object: SchemaSnapshot.Object) -> Bool {
            guard !removed.isEmpty, !SchemaScriptLookup.isView(object.key) else { return false }
            guard let keys = object.rules?.foreignKeys else { return true }
            return keys.contains { key in removed.contains { lookup.refers(key, of: object, to: $0) } }
        }
        let compared = comparison.entries.compactMap(\.target).filter { names.contains($0.key) || canRefer($0) }
        guard !removed.isEmpty else { return Self.byKey(compared) == Self.byKey(objects) }
        let places = Set(names.map { SchemaScriptLookup.Name(schema: $0.database, name: $0.name) })
        let found = objects.filter { object in
            places.contains(SchemaScriptLookup.Name(schema: object.key.database, name: object.key.name)) || canRefer(object)
        }
        return Self.byKey(compared) == Self.byKey(found)
    }

    private static func byKey(_ objects: [SchemaSnapshot.Object]) -> [SchemaObjectKey: SchemaSnapshot.Object] {
        Dictionary(objects.map { ($0.key, $0.withoutViewHead) }, uniquingKeysWith: { first, _ in first })
    }
}

/// What the two sides call things, and which views use what.
struct SchemaScriptLookup: Sendable {
    struct Name: Hashable, Sendable {
        let schema: String?
        let name: String
    }

    let comparison: SchemaComparison
    private(set) var entries: [SchemaObjectKey: SchemaComparison.Entry] = [:]
    private(set) var bySource: [Name: SchemaComparison.Entry] = [:]
    private(set) var byTarget: [Name: SchemaComparison.Entry] = [:]
    /// The words of each view of a side, folded as the engine compares names.
    private(set) var sourceWords: [SchemaObjectKey: Set<String>] = [:]
    private(set) var targetWords: [SchemaObjectKey: Set<String>] = [:]
    private let engine: SchemaSnapshot.Engine

    init(_ comparison: SchemaComparison) {
        self.comparison = comparison
        engine = comparison.spelling.source.engine
        for entry in comparison.entries {
            entries[entry.id] = entry
            if let object = entry.source {
                bySource[Name(schema: object.key.database, name: object.key.name)] = entry
                sourceWords[object.key] = words(object.rules?.viewText)
            }
            if let object = entry.target {
                byTarget[Name(schema: object.key.database, name: object.key.name)] = entry
                targetWords[object.key] = words(object.rules?.viewText)
            }
        }
    }

    func words(_ text: String?) -> Set<String> {
        guard let text else { return [] }
        return Set(CatalogToken.all(in: text, readsBackslashes: engine.readsBackslashes).compactMap { token in
            token.kind == .word || token.kind == .quotedName ? folded(token.name) : nil
        })
    }

    func folded(_ name: String) -> String { engine == .postgres ? name : engine.folded(name) }

    /// Whether `key` of `object` in the target refers to `table`.
    func refers(_ key: TableRules.ForeignKey, of object: SchemaSnapshot.Object, to table: SchemaObjectKey) -> Bool {
        guard let name = key.referencedTable, folded(name) == folded(table.name) else { return false }
        return key.referencedSchema ?? object.key.database == table.database
    }

    /// The foreign keys of one side, each with what the comparison calls it:
    /// its columns and what it refers to, under the names of the source. A key
    /// of SQLite has no other name, and two can have the same columns.
    func foreignKeys(of entry: SchemaComparison.Entry, _ side: SchemaComparison.Side) -> [(key: TableRules.ForeignKey, relation: String)] {
        let compared = comparison.spelling.rules(entry.source, entry.target)
        let spelled = (side == .source ? compared.source : compared.target)?.foreignKeys ?? []
        return zip(entry.object(side)?.rules?.foreignKeys ?? [], spelled).map { (key: $0, relation: TableRuleChange.relation(of: $1)) }
    }

    /// The key of one side that `change` is about.
    ///
    /// - Parameter name: its name on that side.
    func foreignKey(
        of change: TableRuleChange, named name: String?, in entry: SchemaComparison.Entry, _ side: SchemaComparison.Side
    ) -> TableRules.ForeignKey? {
        if let name { return entry.object(side)?.rules?.foreignKeys.first { $0.name == name } }
        return foreignKeys(of: entry, side).first { $0.key.name == nil && $0.relation == change.relation }?.key
    }

    static func isView(_ key: SchemaObjectKey) -> Bool { key.kind == SchemaObjectKind.view.rawValue }

    /// The views of the target that use one of `names`, directly or through
    /// another view, without those of `names` itself.
    func views(using names: Set<SchemaObjectKey>) -> [SchemaSnapshot.Object] {
        var found: Set<SchemaObjectKey> = []
        var wanted = Set(names.map { folded($0.name) })
        let views = comparison.entries.compactMap(\.target).filter { Self.isView($0.key) }
        var isGrowing = true
        while isGrowing {
            isGrowing = false
            for view in views where !found.contains(view.key) && !names.contains(view.key) {
                guard let words = targetWords[view.key], !words.isDisjoint(with: wanted) else { continue }
                found.insert(view.key)
                wanted.insert(folded(view.key.name))
                isGrowing = true
            }
        }
        return views.filter { found.contains($0.key) }
    }

    /// The columns of the target of `entry` that have another name in the
    /// source, by the name in the target.
    func renamedColumns(of entry: SchemaComparison.Entry) -> [String: String] {
        guard let target = entry.target, let source = entry.source else { return [:] }
        let known = Set((source.definition?.columns ?? []).map(\.name))
        return comparison.spelling.target.columnNames(of: target.key).filter { $0.key != $0.value && known.contains($0.value) }
    }
}
