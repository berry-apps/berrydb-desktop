import BerryDriverKit
import Foundation

/// One thing that somebody added, changed or removed in a design, as a list
/// of the edits names it. What it takes to carry it out is the matter of
/// `DesignEditDiff.plan`.
public struct DesignEdit: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable, CaseIterable {
        case added
        case changed
        case removed
    }

    public let subject: BlockedEdit.Subject
    public let kind: Kind
    /// What the element is called now, for a key the columns it is on. Empty
    /// for one without a name yet.
    public let name: String
    /// What a changed element was called before.
    public let formerName: String?

    public init(subject: BlockedEdit.Subject, kind: Kind, name: String, formerName: String? = nil) {
        self.subject = subject
        self.kind = kind
        self.name = name
        self.formerName = formerName
    }

    /// A design has one edit for each of its elements.
    public var id: BlockedEdit.Subject { subject }
}

// MARK: - Removing

extension SchemaDesign {
    /// This design without the table `id` of `original`, and without the keys
    /// of the other tables that refer to it: a server refuses to drop a table
    /// that a key refers to. A table that `original` has not is a new one and
    /// is only taken out.
    public func removing(table id: UUID, of original: SchemaDesign) -> SchemaDesign {
        var result = self
        guard let table = tables.first(where: { $0.id == id }) ?? original.tables.first(where: { $0.id == id }) else { return result }
        if let before = original.tables.first(where: { $0.id == id }) {
            result.dropped.insert(id)
            result.removeKeys(to: [table.plainRef, before.plainRef], except: id)
        } else {
            result.tables.removeAll { $0.id == id }
            result.removeKeys(to: [table.plainRef], except: id)
        }
        return result
    }

    private mutating func removeKeys(to names: Set<TableRef>, except id: UUID) {
        for place in tables.indices where tables[place].id != id {
            let owner = tables[place]
            tables[place].foreignKeys.removeAll { key in
                names.contains { key.refers(to: $0, from: owner) }
            }
        }
    }

    /// This design without a column, the keys on it or to it, and the indexes
    /// on nothing else. An index on more columns stays, and the plan then says
    /// that it uses a removed one: which columns it is to have is a decision.
    public func removing(column id: UUID, of table: UUID, from original: SchemaDesign) -> SchemaDesign {
        var result = self
        guard let place = tables.firstIndex(where: { $0.id == table }),
              let column = tables[place].columns.first(where: { $0.id == id }) else { return result }
        let before = original.tables.first { $0.id == table }
        result.tables[place].columns.removeAll { $0.id == id }
        // Indexes and keys keep the name that a renamed column had.
        var names: Set<String> = [column.name]
        if let former = before?.columns.first(where: { $0.id == id })?.name { names.insert(former) }
        names.subtract(result.tables[place].columns.map(\.name))
        names.remove("")
        result.tables[place].foreignKeys.removeAll { key in key.pairs.contains { names.contains($0.column) } }
        result.tables[place].indexes.removeAll { $0.columns.count == 1 && names.contains($0.columns[0]) }
        let refs = [tables[place].plainRef, before?.plainRef ?? tables[place].plainRef]
        for other in result.tables.indices {
            let owner = result.tables[other]
            result.tables[other].foreignKeys.removeAll { key in
                key.pairs.contains { names.contains($0.referencedColumn) } && refs.contains { key.refers(to: $0, from: owner) }
            }
        }
        return result
    }
}

// MARK: - Renaming

extension SchemaDesign {
    /// This design with another name for the table `id`. The keys that were
    /// pointed at it by its present name follow. Those that nobody edited have
    /// the name from `original`, which the plan understands.
    public func renaming(table id: UUID, to name: String, from original: SchemaDesign) -> SchemaDesign {
        var result = self
        guard let place = tables.firstIndex(where: { $0.id == id }) else { return result }
        let former = tables[place].plainRef
        result.tables[place].name = name
        if !former.name.isBlank { result.renameInKeys(former, to: name, except: original) }
        return result
    }

    /// This design with another name for a column. New and edited indexes and
    /// keys on it follow, as for a table.
    public func renaming(column id: UUID, of table: UUID, to name: String, from original: SchemaDesign) -> SchemaDesign {
        var result = self
        guard let place = tables.firstIndex(where: { $0.id == table }),
              let position = tables[place].columns.firstIndex(where: { $0.id == id }) else { return result }
        let owner = tables[place]
        let former = owner.columns[position].name
        result.tables[place].columns[position].name = name
        // A name that two columns have for a moment says nothing.
        guard !former.isBlank, former != name, !result.tables[place].columns.contains(where: { $0.name == former }) else { return result }
        let before = original.tables.first { $0.id == table }
        for index in owner.indexes.indices where before?.indexes.contains(owner.indexes[index]) != true {
            result.tables[place].indexes[index].columns = owner.indexes[index].columns.map { $0 == former ? name : $0 }
        }
        for other in tables.indices {
            let known = original.tables.first { $0.id == tables[other].id }?.foreignKeys ?? []
            for (key, design) in tables[other].foreignKeys.enumerated() where !known.contains(design) {
                let refers = design.refers(to: owner.plainRef, from: tables[other])
                for pair in design.pairs.indices {
                    if other == place, design.pairs[pair].column == former { result.tables[other].foreignKeys[key].pairs[pair].column = name }
                    if refers, design.pairs[pair].referencedColumn == former {
                        result.tables[other].foreignKeys[key].pairs[pair].referencedColumn = name
                    }
                }
            }
        }
        return result
    }
}

// MARK: - Taking one edit back

extension SchemaDesign {
    /// This design with `edit` of the table `id` as it was in `original`, and
    /// every other edit kept. What was added for something that is gone again
    /// goes with it: a key to a new column would name one that is not there.
    /// Keys that refer to a removed table come back with it, and so do the
    /// keys and the indexes that `removing(column:of:)` removes.
    public func taking(back edit: DesignEdit, of id: UUID, from original: SchemaDesign) -> SchemaDesign {
        var result = self
        let before = original.tables.first { $0.id == id }
        guard let place = tables.firstIndex(where: { $0.id == id }) else {
            // A removed table need not have an edited copy.
            if edit.subject == .table, let before { result.returnKeys(to: before, from: original) }
            result.dropped.remove(id)
            return result
        }
        let table = tables[place]
        switch (edit.subject, before) {
        case (.table, nil):
            result.tables.remove(at: place)
            result.returnKeys(from: original) { $0.refers(to: table.plainRef, from: $1) }
        case (.table, let before?):
            if edit.kind == .removed {
                result.dropped.remove(id)
                result.returnKeys(to: before, from: original)
            } else {
                result.tables[place].name = before.name
                result.tables[place].database = before.database
                result.renameInKeys(table.plainRef, to: before.name, except: original)
            }
        case (.column(let column), _):
            BlockedEdit.restore(column, in: &result.tables[place].columns, from: before?.columns ?? [])
            result.returnUses(of: edit, in: place, from: original)
        case (.index(let index), _):
            BlockedEdit.restore(index, in: &result.tables[place].indexes, from: before?.indexes ?? [])
        case (.foreignKey(let key), _):
            BlockedEdit.restore(key, in: &result.tables[place].foreignKeys, from: before?.foreignKeys ?? [])
        case (.primaryKey, _), (.check, _):
            let blocked = BlockedEdit(subject: edit.subject, name: edit.name, reason: .incomplete)
            if let before { result.tables[place] = blocked.reverted(in: table, original: before) }
        }
        return result
    }

    /// Every key of `original` that refers to `table`, or to one `column` of
    /// it, and is missing.
    private mutating func returnKeys(to table: TableDesign, column: String? = nil, from original: SchemaDesign) {
        for before in original.tables {
            guard let place = tables.firstIndex(where: { $0.id == before.id }) else { continue }
            let kept = Set(tables[place].foreignKeys.map(\.id))
            for key in before.foreignKeys where !kept.contains(key.id) && key.refers(to: table.plainRef, from: before) {
                if let column, !key.pairs.contains(where: { $0.referencedColumn == column }) { continue }
                BlockedEdit.restore(key.id, in: &tables[place].foreignKeys, from: before.foreignKeys)
            }
        }
    }

    /// This design without what `blocked` says cannot be done. Where that is a
    /// key to something another edit removes, the removed thing comes back.
    public func taking(back blocked: BlockedEdit, of id: UUID, from original: SchemaDesign) -> SchemaDesign {
        let before = original.tables.first { $0.id == id }
        guard !dropped.contains(id), let place = tables.firstIndex(where: { $0.id == id }) else {
            return taking(back: DesignEdit(subject: .table, kind: .removed, name: blocked.name), of: id, from: original)
        }
        let table = tables[place]
        if case .foreignKey(let id) = blocked.subject, let key = table.foreignKeys.first(where: { $0.id == id }) {
            let parent = original.tables.first { key.refers(to: $0.plainRef, from: table) }
            if case .referencesDroppedTable = blocked.reason, let parent {
                return taking(back: DesignEdit(subject: .table, kind: .removed, name: parent.name), of: parent.id, from: original)
            }
            if case .usesRemovedColumn(let name) = blocked.reason, let parent, !key.pairs.contains(where: { $0.column == name }),
               let column = parent.columns.first(where: { $0.name == name }) {
                let edit = DesignEdit(subject: .column(column.id), kind: .removed, name: name)
                return taking(back: edit, of: parent.id, from: original)
            }
        }
        var result = self
        if blocked.reason == .unsupportedEngine, before == nil {
            result.tables.remove(at: place)
        } else {
            // A new table is compared with nothing, so the part goes.
            result.tables[place] = blocked.reverted(in: table, original: before ?? TableDesign(name: table.name, database: table.database))
        }
        return result
    }

    /// Each key for which `isLost` holds, as `original` has it. A new one goes.
    private mutating func returnKeys(from original: SchemaDesign, where isLost: (ForeignKeyDesign, TableDesign) -> Bool) {
        for place in tables.indices {
            let table = tables[place]
            let before = original.tables.first { $0.id == table.id }
            for key in table.foreignKeys where isLost(key, table) {
                BlockedEdit.restore(key.id, in: &tables[place].foreignKeys, from: before?.foreignKeys ?? [])
            }
        }
    }

    /// The keys that were pointed at a table by the name it has no more. One
    /// that nobody edited has the name from before anyway.
    private mutating func renameInKeys(_ table: TableRef, to name: String, except original: SchemaDesign) {
        guard table.name != name else { return }
        for place in tables.indices {
            let owner = tables[place]
            let before = original.tables.first { $0.id == owner.id }?.foreignKeys ?? []
            for (position, key) in owner.foreignKeys.enumerated() where key.refers(to: table, from: owner) && !before.contains(key) {
                tables[place].foreignKeys[position].referencedTable = name
            }
        }
    }

    /// Indexes and keys on a column that was taken back: they follow the name
    /// it has again, or go when it was a new one.
    private mutating func returnUses(of edit: DesignEdit, in place: Int, from original: SchemaDesign) {
        let table = tables[place]
        let name = edit.name
        let before = original.tables.first { $0.id == table.id }
        if edit.kind == .removed {
            guard let before else { return }
            let kept = Set(table.indexes.map(\.id) + table.foreignKeys.map(\.id))
            for index in before.indexes where !kept.contains(index.id) && index.columns == [name] {
                BlockedEdit.restore(index.id, in: &tables[place].indexes, from: before.indexes)
            }
            for key in before.foreignKeys where !kept.contains(key.id) && key.pairs.contains(where: { $0.column == name }) {
                BlockedEdit.restore(key.id, in: &tables[place].foreignKeys, from: before.foreignKeys)
            }
            returnKeys(to: before, column: name, from: original)
            return
        }
        // A name another column has by now means that one.
        guard !name.isBlank, name != edit.formerName, !table.columns.contains(where: { $0.name == name }) else { return }
        if edit.kind == .added {
            for index in table.indexes where index.columns.contains(name) {
                BlockedEdit.restore(index.id, in: &tables[place].indexes, from: before?.indexes ?? [])
            }
            for key in table.foreignKeys where key.pairs.contains(where: { $0.column == name }) {
                BlockedEdit.restore(key.id, in: &tables[place].foreignKeys, from: before?.foreignKeys ?? [])
            }
            returnKeys(from: original) { key, owner in
                key.refers(to: table.plainRef, from: owner) && key.pairs.contains { $0.referencedColumn == name }
            }
            return
        }
        guard let former = edit.formerName else { return }
        for position in table.indexes.indices {
            tables[place].indexes[position].columns = table.indexes[position].columns.map { $0 == name ? former : $0 }
        }
        for owner in tables.indices {
            let refers = tables[owner].foreignKeys.map { $0.refers(to: table.plainRef, from: tables[owner]) }
            for (position, isReferring) in refers.enumerated() {
                for pair in tables[owner].foreignKeys[position].pairs.indices {
                    let columns = tables[owner].foreignKeys[position].pairs[pair]
                    if owner == place, columns.column == name { tables[owner].foreignKeys[position].pairs[pair].column = former }
                    if isReferring, columns.referencedColumn == name {
                        tables[owner].foreignKeys[position].pairs[pair].referencedColumn = former
                    }
                }
            }
        }
    }
}

extension ForeignKeyDesign {
    /// Whether the key of `table` names `target`, which has no `catalog`.
    public func refers(to target: TableRef, from table: TableDesign) -> Bool {
        referencedTable == target.name && (referencedSchema ?? table.database) == target.database
    }
}

// MARK: - A table that changed on the server

extension TableDesign {
    /// What is different in `current`, a later reading of this table. Nil when
    /// both describe the same table, and empty when they differ in something
    /// that a design does not show, such as the filter of an index.
    public func differences(in current: TableDesign, driver: DriverID) -> [DesignEdit]? {
        guard !current.hasSameDefinition(as: self) else { return nil }
        let now = Self.adopt(current, original: self, edited: self)
        let edits = DesignEditDiff.edits(original: SchemaDesign(tables: [self]), edited: SchemaDesign(tables: [now]), driver: driver)
        return edits[id] ?? []
    }

    /// The edits between `original` and this copy of it, made on `current`, a
    /// later reading of the same table. Where both changed one thing, the edit
    /// is kept. What was to be added and is there by now counts as done, and
    /// what was edited and is gone stays gone, with the new indexes and keys
    /// on it.
    ///
    /// Elements are recognised by name and keep the ids they have here, since
    /// everything on screen refers to those.
    public func rebased(
        from original: TableDesign, onto current: TableDesign, driver: DriverID
    ) -> (original: TableDesign, design: TableDesign) {
        let now = Self.adopt(current, original: original, edited: self)
        return (now, carried(from: original, onto: now, driver: driver))
    }

    /// The edits between `original` and this copy of it, made on `now`, whose
    /// elements have the ids of this design where they are the same ones.
    /// Nothing is matched by name.
    public func carried(from original: TableDesign, onto now: TableDesign, driver: DriverID) -> TableDesign {
        let mine = DesignEditDiff.settled(self, from: original, driver: driver)
        var design = now
        if name != original.name { design.name = name }

        design.columns = Self.merge(now.columns, original: original.columns, edited: mine.columns) { before, mine, now in
            var column = now
            if mine.name != before.name { column.name = mine.name }
            if mine.type != before.type { column.type = mine.type }
            if mine.isNullable != before.isNullable { column.isNullable = mine.isNullable }
            if mine.isPrimaryKey != before.isPrimaryKey { column.isPrimaryKey = mine.isPrimaryKey }
            if mine.defaultValue != before.defaultValue { column.defaultValue = mine.defaultValue }
            return column
        }
        let left = Set(design.columns.map(\.id))
        let gone = Set(mine.columns.filter { !left.contains($0.id) }.map(\.name)).subtracting(design.columns.map(\.name))

        // An index that keeps the names it was read with was not edited, also
        // when a column of it was renamed.
        let indexes = Dictionary(self.indexes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        design.indexes = Self.merge(now.indexes, original: original.indexes, edited: mine.indexes) { before, mine, now in
            var index = now
            if mine.name != before.name { index.name = mine.name }
            if mine.isUnique != before.isUnique { index.isUnique = mine.isUnique }
            if mine.constraint != before.constraint { index.constraint = mine.constraint }
            let isMoved = indexes[mine.id]?.columns != before.columns
            if isMoved, gone.isDisjoint(with: mine.columns) { index.columns = mine.columns }
            return index
        }
        let settledIndexes = Set(now.indexes.map(\.id))
        design.indexes.removeAll { !settledIndexes.contains($0.id) && !gone.isDisjoint(with: $0.columns) }

        let keys = Dictionary(foreignKeys.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        design.foreignKeys = Self.merge(now.foreignKeys, original: original.foreignKeys, edited: mine.foreignKeys) { before, mine, now in
            guard let raw = keys[mine.id], raw != before, gone.isDisjoint(with: mine.pairs.map(\.column)) else { return now }
            var key = now
            if raw.pairs != before.pairs { key.pairs = mine.pairs }
            key.referencedSchema = mine.referencedSchema
            key.referencedTable = mine.referencedTable
            key.onDelete = mine.onDelete
            key.onUpdate = mine.onUpdate
            return key
        }
        let settledKeys = Set(now.foreignKeys.map(\.id))
        design.foreignKeys.removeAll { !settledKeys.contains($0.id) && !gone.isDisjoint(with: $0.pairs.map(\.column)) }

        design.checks = now.checks.map { checks in
            Self.merge(checks, original: original.checks ?? [], edited: mine.checks ?? []) { before, mine, now in
                var check = now
                if mine.name != before.name { check.name = mine.name }
                if mine.condition != before.condition { check.condition = mine.condition }
                return check
            }
        }
        return design
    }

    /// `current` with the ids that its elements have in `original` or, for one
    /// that was added or renamed since, in `edited`.
    private static func adopt(_ current: TableDesign, original: TableDesign, edited: TableDesign) -> TableDesign {
        var table = current
        table.id = original.id
        adopt(\.id, in: &table.columns, from: [original.columns, edited.columns]) { $0.name == $1.name }
        let known = Set(original.indexes.map(\.id))
        // One whose build did not end is not the index that is to be added.
        adopt(\.id, in: &table.indexes, from: [original.indexes, edited.indexes]) { one, other in
            one.name == other.name && (known.contains(one.id) || other.extras?.contains(TableRules.Index.incomplete) != true)
        }
        adopt(\.id, in: &table.foreignKeys, from: [original.foreignKeys, edited.foreignKeys]) { one, other in
            if let name = one.constraintName, let otherName = other.constraintName { return name == otherName }
            return one.pairs == other.pairs && one.referencedTable == other.referencedTable
        }
        if var checks = table.checks {
            adopt(\.id, in: &checks, from: [original.checks ?? [], edited.checks ?? []]) { one, other in
                guard one.ownColumn == other.ownColumn else { return false }
                // The server names a check that was added without a name.
                return one.name == other.name || (one.name.isBlank && one.condition == other.condition)
            }
            table.checks = checks
        }
        return table
    }

    private static func adopt<Element>(
        _ id: WritableKeyPath<Element, UUID>, in elements: inout [Element], from known: [[Element]],
        isSame: (Element, Element) -> Bool
    ) {
        var taken: Set<UUID> = []
        var matched: Set<Int> = []
        for candidates in known {
            for place in elements.indices where !matched.contains(place) {
                let element = elements[place]
                let match = candidates.first { !taken.contains($0[keyPath: id]) && isSame($0, element) }
                guard let match else { continue }
                elements[place][keyPath: id] = match[keyPath: id]
                taken.insert(match[keyPath: id])
                matched.insert(place)
            }
        }
    }

    private static func merge<Element: Identifiable>(
        _ current: [Element], original: [Element], edited: [Element],
        combine: (_ before: Element, _ mine: Element, _ now: Element) -> Element
    ) -> [Element] {
        let before = Dictionary(original.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let mine = Dictionary(edited.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let now = Set(current.map(\.id))
        var result: [Element] = []
        for element in current {
            guard let old = before[element.id] else {
                result.append(element)
                continue
            }
            // Removed here when there is no edited one.
            if let edited = mine[element.id] { result.append(combine(old, edited, element)) }
        }
        return result + edited.filter { before[$0.id] == nil && !now.contains($0.id) }
    }
}
