import BerryDriverKit
import BerryStore

/// Which differences have to be in one script. The names in the ids are not
/// checked here: a difference that does not exist is needed by nobody.
extension SchemaScriptItems {
    func needs(of item: Item) -> Set<Item.ID> {
        guard let entry = lookup.entries[item.id.object] else { return [] }
        switch item.id.action {
        case .drop: return entry.target.map { usesOfRemoved(item, entry, $0) } ?? []
        case .rename: return entry.target.map { viewsWithOldName(item, $0) } ?? []
        case .create, .change:
            var needs: Set<Item.ID> = []
            if let one = entry.source { needs = used(by: item, entry, one) }
            // A key or an index that is made again is removed first.
            if item.id.action == .change, let other = entry.target { needs.formUnion(usesOfRemoved(item, entry, other)) }
            return needs
        }
    }

    // MARK: - What a new definition uses

    /// The columns of `entry`, by their names in the source, that have to be
    /// added or renamed first.
    private func made(_ columns: some Sequence<String>, of entry: Entry) -> Set<Item.ID> {
        let new = Set(entry.definition?.columnsRemoved ?? [])
        let renamed = Set(lookup.renamedColumns(of: entry).values)
        var ids: Set<Item.ID> = []
        for column in columns {
            if new.contains(column) { ids.insert(.init(object: entry.id, part: .column(column), action: .create)) }
            if renamed.contains(column) { ids.insert(.init(object: entry.id, part: .columnName(column), action: .rename)) }
        }
        return ids
    }

    private func columns(in text: String?, of entry: Entry) -> [String] {
        let words = lookup.words(text)
        return (entry.source?.definition?.columns ?? []).map(\.name).filter { words.contains(lookup.folded($0)) }
    }

    /// The table or view of the source, when the target does not have it yet
    /// or has it under another name.
    private func made(_ entry: Entry) -> Set<Item.ID> {
        if entry.target == nil { return [.init(object: entry.id, part: .object, action: .create)] }
        return entry.targetName == nil ? [] : [.init(object: entry.id, part: .tableName, action: .rename)]
    }

    private func used(by item: Item, _ entry: Entry, _ one: SchemaSnapshot.Object) -> Set<Item.ID> {
        let rules = one.rules
        switch item.id.part {
        case .object:
            if SchemaScriptLookup.isView(one.key) { return usedByView(one) }
            return (rules?.foreignKeys ?? []).reduce(into: []) { $0.formUnion(target(of: $1, from: entry)) }
        case .column(let name):
            let facts = rules?.columns.first { $0.name == name }
            return made(columns(in: facts?.expression, of: entry).filter { $0 != name }, of: entry)
        case .primaryKey:
            return made(rules?.constraints.first { $0.kind == .primaryKey }?.columns ?? [], of: entry)
        case .index:
            guard let index = rules?.indexes.first(where: { $0.name == item.sourceName }) else { return [] }
            var names = (index.included ?? []) + columns(in: index.filter, of: entry)
            for part in index.parts { names += part.isExpression == true ? columns(in: part.text, of: entry) : [part.text] }
            return made(names, of: entry)
        case .check:
            let check = rules?.constraints.first { $0.kind == .check && $0.name == item.sourceName }
            return made(columns(in: check?.definition, of: entry), of: entry)
        case .foreignKey(let relation):
            let change = entry.rules.first { $0.part == .foreignKey && ($0.relation ?? $0.name ?? "") == relation }
            guard let change, let key = lookup.foreignKey(of: change, named: item.sourceName, in: entry, .source) else { return [] }
            return made(key.columns, of: entry).union(target(of: key, from: entry))
        case .tableName, .columnName, .columnOrder, .exclusion, .options, .comment: return []
        }
    }

    /// The table that a key of the source refers to, its columns and what
    /// makes them unique.
    private func target(of key: TableRules.ForeignKey, from entry: Entry) -> Set<Item.ID> {
        let schema = key.referencedSchema ?? entry.source?.key.database
        guard let table = key.referencedTable, let parent = lookup.bySource[Name(schema: schema, name: table)] else { return [] }
        guard parent.id != entry.id || parent.target != nil else { return [] }
        var ids = made(parent)
        guard parent.target != nil else { return ids }
        ids.formUnion(made(key.referencedColumns, of: parent))
        let wanted = Set(key.referencedColumns)
        for constraint in parent.source?.rules?.constraints ?? [] where Set(constraint.columns ?? []) == wanted {
            switch constraint.kind {
            case .primaryKey: ids.formUnion(Self.making(.primaryKey, of: parent))
            case .unique: ids.formUnion(Self.making(.index(constraint.name ?? ""), of: parent))
            case .check, .exclusion: break
            }
        }
        for index in parent.source?.rules?.indexes ?? [] where index.isUnique && Set(index.parts.map(\.text)) == wanted {
            ids.formUnion(Self.making(.index(index.name), of: parent))
        }
        return ids
    }

    private static func making(_ part: Item.Part, of entry: Entry) -> Set<Item.ID> {
        [Item.ID(object: entry.id, part: part, action: .create), Item.ID(object: entry.id, part: part, action: .change)]
    }

    func usedByView(_ view: SchemaSnapshot.Object) -> Set<Item.ID> {
        let words = lookup.words(view.rules?.viewText)
        var ids: Set<Item.ID> = []
        for other in lookup.comparison.entries where other.id != view.key {
            guard let object = other.source, words.contains(lookup.folded(object.key.name)) else { continue }
            ids.formUnion(made(other))
            if SchemaScriptLookup.isView(object.key) {
                ids.insert(.init(object: other.id, part: .object, action: .change))
            } else if other.target != nil {
                let names = (object.definition?.columns ?? []).map(\.name).filter { words.contains(lookup.folded($0)) }
                ids.formUnion(made(names, of: other))
            }
        }
        return ids
    }

    // MARK: - What uses something that goes

    /// The difference of `view`, which only exists where the target has
    /// another text than the source or no such view is in the source.
    private func own(_ view: Entry) -> Set<Item.ID> {
        [.init(object: view.id, part: .object, action: .change), .init(object: view.id, part: .object, action: .drop)]
    }

    /// The views of the target with all of `names` in their text.
    private func views(with names: [String]) -> Set<Item.ID> {
        lookup.comparison.entries.reduce(into: []) { ids, entry in
            guard let object = entry.target, SchemaScriptLookup.isView(object.key), let words = lookup.targetWords[object.key],
                  names.allSatisfy({ words.contains(lookup.folded($0)) }) else { return }
            ids.formUnion(own(entry))
        }
    }

    private func viewsWithOldName(_ item: Item, _ other: SchemaSnapshot.Object) -> Set<Item.ID> {
        guard case .columnName = item.id.part, let name = item.targetName else { return views(with: [other.key.name]) }
        return views(with: [other.key.name, name])
    }

    /// The items about the foreign keys of the target that refer to `table`,
    /// and with `columns` to exactly these.
    private func keys(to table: SchemaObjectKey, columns: Set<String>?, orAnyOf any: String? = nil) -> Set<Item.ID> {
        lookup.comparison.entries.reduce(into: []) { ids, entry in
            guard let object = entry.target else { return }
            for key in object.rules?.foreignKeys ?? [] {
                guard lookup.refers(key, of: object, to: table) else { continue }
                if let columns, Set(key.referencedColumns) != columns { continue }
                if let any, !key.referencedColumns.contains(any) { continue }
                ids.formUnion(items(about: key, of: entry))
                if entry.source == nil, object.key != table { ids.insert(.init(object: entry.id, part: .object, action: .drop)) }
            }
        }
    }

    func items(about key: TableRules.ForeignKey, of entry: Entry) -> Set<Item.ID> {
        let changes = entry.rules.filter { $0.part == .foreignKey && $0.kind != .removed }
        guard !changes.isEmpty else { return [] }
        let relation = key.name == nil ? lookup.foreignKeys(of: entry, .target).first { $0.key == key }?.relation : nil
        let own = changes.filter { change in key.name.map { change.name == $0 } ?? (relation != nil && change.relation == relation) }
        return Set(own.map { change in
            Item.ID(object: entry.id, part: .foreignKey(change.relation ?? change.name ?? ""), action: change.kind == .added ? .drop : .change)
        })
    }

    private func usesOfRemoved(_ item: Item, _ entry: Entry, _ other: SchemaSnapshot.Object) -> Set<Item.ID> {
        let rules = other.rules
        switch item.id.part {
        case .object:
            guard item.id.action == .drop else { return [] }
            let users = views(with: [other.key.name])
            return SchemaScriptLookup.isView(other.key) ? users : users.union(keys(to: other.key, columns: nil))
        case .primaryKey:
            return keys(to: other.key, columns: Set(rules?.constraints.first { $0.kind == .primaryKey }?.columns ?? []))
        case .index:
            guard let index = rules?.indexes.first(where: { $0.name == item.targetName }), index.isUnique else { return [] }
            return keys(to: other.key, columns: Set(index.parts.map(\.text)))
        case .column(let name):
            guard item.id.action == .drop else { return [] }
            var users = views(with: [other.key.name, name])
            users.formUnion(keys(to: other.key, columns: nil, orAnyOf: name))
            users.formUnion(parts(with: name, entry, other))
            return users
        case .tableName, .columnName, .columnOrder, .check, .exclusion, .foreignKey, .options, .comment: return []
        }
    }

    /// The items about the parts of the target that use its column `name`.
    private func parts(with name: String, _ entry: Entry, _ other: SchemaSnapshot.Object) -> Set<Item.ID> {
        let rules = other.rules ?? TableRules()
        let word = lookup.folded(name)
        func uses(_ text: String?) -> Bool { lookup.words(text).contains(word) }
        var parts: Set<Item.Part> = []
        for constraint in rules.constraints where constraint.columns?.contains(name) == true || uses(constraint.definition) {
            switch constraint.kind {
            case .primaryKey: parts.insert(.primaryKey)
            case .unique: parts.insert(.index(constraint.name ?? ""))
            case .check: parts.insert(.check(constraint.name ?? ""))
            case .exclusion: parts.insert(.exclusion(constraint.name ?? ""))
            }
        }
        for index in rules.indexes {
            let isUsed = index.included?.contains(name) == true || uses(index.filter)
                || index.parts.contains { $0.isExpression == true ? uses($0.text) : $0.text == name }
            if isUsed { parts.insert(.index(index.name)) }
        }
        var ids: Set<Item.ID> = []
        for part in parts {
            ids.insert(Item.ID(object: entry.id, part: part, action: .drop))
            ids.insert(Item.ID(object: entry.id, part: part, action: .change))
        }
        for key in rules.foreignKeys where key.columns.contains(name) { ids.formUnion(items(about: key, of: entry)) }
        return ids
    }
}
