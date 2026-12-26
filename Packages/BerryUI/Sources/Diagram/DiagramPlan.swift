import BerryCore
import BerryDiagram
import BerryDriverKit
import Foundation

/// The changes that somebody plans for tables, as a diagram draws them over
/// what was read. What was read stays as it is: it says what the server has,
/// and a plan can be taken back.
struct DiagramPlan: Sendable, Equatable {
    /// The tables of the plan as they are, and as they will be, with the final
    /// names wherever one is used.
    private let original: SchemaDesign
    private let edited: SchemaDesign
    private let edits: [UUID: [DesignEdit]]
    /// The new tables that a diagram shows although no key joins them to it.
    private var ownTables: Set<UUID> = []

    /// Nil when nothing is planned.
    init?(original: SchemaDesign, edited: SchemaDesign, driver: DriverID) {
        edits = DesignEditDiff.edits(original: original, edited: edited, driver: driver)
        guard !edits.isEmpty else { return nil }
        self.original = original
        self.edited = edited.settled(from: original, driver: driver)
    }

    func showing(_ tables: Set<UUID>) -> DiagramPlan {
        var plan = self
        plan.ownTables = tables
        return plan
    }

    /// The card of a new table. No table that was read has such an id: that
    /// of a table always holds a separator, which this has not.
    static func node(ofNew table: UUID) -> DiagramNodeID { DiagramNodeID(rawValue: newPrefix + table.uuidString) }
    private static let newPrefix = "new:"

    static func isNew(_ node: DiagramNodeID) -> Bool { newTable(node) != nil }

    static func newTable(_ node: DiagramNodeID) -> UUID? {
        node.rawValue.hasPrefix(newPrefix) ? UUID(uuidString: String(node.rawValue.dropFirst(newPrefix.count))) : nil
    }

    // MARK: Drawing

    func applied(to model: DiagramModel) -> DiagramModel {
        Overlay(self, on: model).model
    }

    /// The work on one model, with what is looked up again and again.
    private struct Overlay {
        private let plan: DiagramPlan
        private let originals: [DiagramNodeID: TableDesign]
        private let designs: [UUID: TableDesign]
        /// The card of each planned table, by the name it gets.
        private let nodes: [TableRef: DiagramNodeID]
        private(set) var model: DiagramModel

        init(_ plan: DiagramPlan, on model: DiagramModel) {
            self.plan = plan
            self.model = model
            originals = Dictionary(plan.original.tables.map { ($0.node, $0) }, uniquingKeysWith: { first, _ in first })
            designs = Dictionary(plan.edited.tables.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let former = Dictionary(plan.original.tables.map { ($0.id, $0.node) }, uniquingKeysWith: { first, _ in first })
            nodes = Dictionary(plan.edited.tables.filter { !plan.edited.dropped.contains($0.id) }.map { table in
                (table.plainRef, former[table.id] ?? DiagramPlan.node(ofNew: table.id))
            }, uniquingKeysWith: { first, _ in first })
            showTables()
            showNewTables()
            showKeys()
        }

        private func isDropped(_ table: TableDesign) -> Bool { plan.edited.dropped.contains(table.id) }

        /// The design a table gets. Nil when nothing about it is planned.
        private func design(of table: TableDesign) -> TableDesign? {
            plan.edits[table.id] == nil || isDropped(table) ? nil : designs[table.id]
        }

        // MARK: Tables

        private mutating func showTables() {
            for place in model.tables.indices {
                let card = model.tables[place]
                guard let before = originals[card.id] else { continue }
                if isDropped(before) {
                    model.tables[place].mark = .removed
                } else if let now = design(of: before) {
                    model.tables[place] = changed(card, before: before, now: now)
                }
            }
        }

        private func changed(_ card: DiagramTable, before: TableDesign, now: TableDesign) -> DiagramTable {
            var kinds: [UUID: DesignEdit.Kind] = [:]
            for edit in plan.edits[before.id] ?? [] {
                if case .column(let id) = edit.subject { kinds[id] = edit.kind }
            }
            let inKeys = keyColumns(before: before, now: now)
            let read = Dictionary(card.columns.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            let names = Set(now.columns.map(\.name))
            var columns: [DiagramColumn] = []
            for column in before.columns {
                guard let edited = now.columns.first(where: { $0.id == column.id }) else {
                    // The name can belong to another column by now, whose row
                    // says what the table will have.
                    guard !names.contains(column.name) else { continue }
                    var row = read[column.name] ?? DiagramColumn(column, isForeignKey: false)
                    row.mark = .removed
                    columns.append(row)
                    continue
                }
                if let kind = kinds[column.id] {
                    var row = DiagramColumn(edited, isForeignKey: inKeys.contains(edited.name))
                    row.mark = DiagramMark(kind)
                    columns.append(row)
                } else if var row = read[column.name] {
                    row.isForeignKey = inKeys.contains(edited.name)
                    columns.append(row)
                }
            }
            // Read after the design was.
            let known = Set(before.columns.map(\.name)).union(names)
            columns += card.columns.filter { !known.contains($0.name) }
            let kept = Set(before.columns.map(\.id))
            for column in now.columns where !kept.contains(column.id) && !column.name.isEmpty {
                var row = DiagramColumn(column, isForeignKey: inKeys.contains(column.name))
                row.mark = .added
                columns.append(row)
            }
            var result = card
            result.ref = now.plainRef
            result.columns = columns
            result.uniqueKeys = now.uniqueKeys
            result.mark = .changed
            return result
        }

        /// The columns of every key, also of one that is to go: its line is
        /// still drawn and starts at them.
        private func keyColumns(before: TableDesign, now: TableDesign) -> Set<String> {
            var columns = Set(now.foreignKeys.flatMap(\.pairs).map(\.column))
            let kept = Set(now.foreignKeys.map(\.id))
            for key in before.foreignKeys where !kept.contains(key.id) {
                columns.formUnion(key.pairs.map { TableDesign.name($0.column, from: before, in: now) })
            }
            return columns
        }

        /// A new table is on the diagram it was made on, and on every other
        /// one that shows a table at the other end of one of its keys.
        private mutating func showNewTables() {
            let shown = Set(model.tables.map(\.id))
            let known = Set(plan.original.tables.map(\.id))
            let new = plan.edited.tables.filter { !known.contains($0.id) && !$0.name.isEmpty }
            var referred: Set<DiagramNodeID> = []
            for node in shown {
                guard let before = originals[node], let now = design(of: before) else { continue }
                for key in now.foreignKeys { referred.insert(target(of: key, in: now).node) }
            }
            for table in new {
                let node = DiagramPlan.node(ofNew: table.id)
                let refersHere = table.foreignKeys.contains { shown.contains(target(of: $0, in: table).node) }
                guard plan.ownTables.contains(table.id) || refersHere || referred.contains(node) else { continue }
                let inKeys = Set(table.foreignKeys.flatMap(\.pairs).map(\.column))
                var card = DiagramTable(
                    id: node, ref: table.plainRef,
                    columns: table.columns.filter { !$0.name.isEmpty }.map { DiagramColumn($0, isForeignKey: inKeys.contains($0.name)) },
                    uniqueKeys: table.uniqueKeys, state: .loaded
                )
                card.mark = .added
                model.tables.append(card)
            }
        }

        // MARK: Keys

        private func target(of key: ForeignKeyDesign, in table: TableDesign) -> (ref: TableRef, node: DiagramNodeID) {
            let ref = TableRef(database: key.referencedSchema ?? table.database, name: key.referencedTable)
            return (ref, nodes[ref] ?? DiagramNodeID(ref))
        }

        private mutating func showKeys() {
            model.relationships = model.relationships.map { planned($0) }
            var added: [DiagramRelationship] = []
            for card in model.tables {
                let before = originals[card.id]
                let new = DiagramPlan.newTable(card.id).flatMap { designs[$0] }
                let edited = before.flatMap { design(of: $0) }
                guard let now = new ?? edited else { continue }
                let kept = Set((before?.foreignKeys ?? []).map(\.id))
                for key in now.foreignKeys where !kept.contains(key.id) && key.isDrawn {
                    added.append(relationship(key, of: now, on: card.id, columns: card.columns))
                }
            }
            model.relationships += added
            let columns = Dictionary(model.tables.map { ($0.id, Set($0.columns.map(\.name))) }, uniquingKeysWith: { first, _ in first })
            // A likely relationship that is to be a key is that one line.
            model.guesses.removeAll { guess in
                let pairs = Set(guess.constraint.pairs)
                let isKey = added.contains { key in
                    key.child == guess.child && key.parent == guess.parent && Set(key.constraint.pairs) == pairs
                }
                let (child, parent) = (columns[guess.child] ?? [], columns[guess.parent] ?? [])
                let isThere = pairs.allSatisfy { pair in
                    guard child.contains(pair.column) else { return false }
                    return pair.referencedColumn.map { parent.contains($0) } ?? true
                }
                return isKey || !isThere
            }
        }

        /// A key that was read, with what is planned for it.
        private func planned(_ key: DiagramRelationship) -> DiagramRelationship {
            var key = key
            guard let before = originals[key.child] else { return following(key) }
            if isDropped(before) {
                key.mark = .removed
                return key
            }
            let constraint = key.constraint
            guard let now = design(of: before),
                  let former = before.foreignKeys.first(where: { $0.isSame(as: constraint, in: before) }) else { return following(key) }
            guard let edited = now.foreignKeys.first(where: { $0.id == former.id }) else {
                key.constraint = key.constraint.with(source: now.plainRef, pairs: key.constraint.pairs.map {
                    .init(column: TableDesign.name($0.column, from: before, in: now), referencedColumn: $0.referencedColumn)
                })
                key.mark = .removed
                return key
            }
            let isEdited = plan.edits[before.id]?.contains { $0.subject == .foreignKey(former.id) } == true
            if isEdited {
                let columns = model.tables.first { $0.id == key.child }?.columns ?? []
                var result = relationship(edited, of: now, on: key.child, columns: columns, id: key.id)
                result.mark = .changed
                return result
            }
            let place = target(of: edited, in: now)
            key.constraint = key.constraint.with(source: now.plainRef, target: place.ref, pairs: edited.pairs.map(\.planned))
            return key
        }

        /// A key of a table without a plan, by the names that its parent gets.
        private func following(_ key: DiagramRelationship) -> DiagramRelationship {
            guard let before = originals[key.parent], let now = design(of: before) else { return key }
            var key = key
            key.constraint = key.constraint.with(target: now.plainRef, pairs: key.constraint.pairs.map { pair in
                .init(column: pair.column, referencedColumn: pair.referencedColumn.map { TableDesign.name($0, from: before, in: now) })
            })
            return key
        }

        private func relationship(
            _ key: ForeignKeyDesign, of table: TableDesign, on card: DiagramNodeID, columns: [DiagramColumn], id: String? = nil
        ) -> DiagramRelationship {
            let place = target(of: key, in: table)
            let constraint = ForeignKeyConstraint(
                source: table.plainRef, target: place.ref, name: key.constraintName, ordinal: 0, pairs: key.pairs.map(\.planned),
                onDelete: key.onDelete, onUpdate: key.onUpdate, isEnforced: nil, isValidated: nil
            )
            let read = columns.map {
                ColumnInfo(name: $0.name, declaredType: $0.type, isNullable: $0.isNullable, defaultValue: nil, isPrimaryKey: $0.isPrimaryKey)
            }
            var result = DiagramRelationship(
                id: id ?? DiagramPlan.relationship(ofNew: key.id), child: card, parent: place.node, constraint: constraint,
                cardinality: DiagramCardinality(of: constraint, columns: read, uniqueKeys: table.uniqueKeys)
            )
            result.mark = .added
            return result
        }
    }

    // MARK: What a card or a line stands for

    static func relationship(ofNew key: UUID) -> String { newPrefix + key.uuidString }

    /// The table of the plan that a card shows.
    func table(on node: DiagramNodeID) -> UUID? {
        DiagramPlan.newTable(node) ?? original.tables.first { $0.node == node }?.id
    }

    /// The key of the plan that a line stands for, with its table.
    func key(of line: DiagramRelationship) -> (table: UUID, key: UUID)? {
        guard let table = table(on: line.child) else { return nil }
        if line.id.hasPrefix(Self.newPrefix) {
            return UUID(uuidString: String(line.id.dropFirst(Self.newPrefix.count))).map { (table, $0) }
        }
        guard let before = original.tables.first(where: { $0.id == table }) else { return nil }
        // The line has the names from after the changes.
        let id = before.foreignKeys.first { key in
            guard let name = key.constraintName, let own = line.constraint.name else { return false }
            return name == own
        }?.id
        if let id { return (table, id) }
        let designs = [before] + edited.tables.filter { $0.id == table }
        for design in designs {
            if let key = design.foreignKeys.first(where: { $0.isSame(as: line.constraint, in: design) }) { return (table, key.id) }
        }
        return nil
    }

    /// The card of a table of the plan.
    func node(of table: UUID) -> DiagramNodeID {
        original.tables.first { $0.id == table }?.node ?? Self.node(ofNew: table)
    }
}

extension DiagramReading {
    /// With what is planned for its tables. The cards of groups stand for
    /// names alone.
    func showing(_ plan: DiagramPlan?) -> DiagramReading {
        guard let plan, groups.isEmpty else { return self }
        var reading = self
        reading.model = plan.applied(to: model)
        return reading
    }
}

extension TableDesign {
    /// The card of the table, once it is there.
    var node: DiagramNodeID { DiagramNodeID(plainRef) }

    /// The keys that a row of the table can be found by.
    var uniqueKeys: [UniqueKey] {
        let primary = columns.filter(\.isPrimaryKey).map(\.name)
        let unique = indexes.filter { $0.isUnique && $0.extras?.isEmpty == true }.map { UniqueKey(name: $0.name, columns: $0.columns) }
        return (primary.isEmpty ? [] : [UniqueKey(name: nil, columns: primary)]) + unique
    }

    /// The name that a column of `before` has in `now`, or the one it had
    /// where it is gone.
    static func name(_ column: String, from before: TableDesign, in now: TableDesign) -> String {
        guard let id = before.columns.first(where: { $0.name == column })?.id else { return column }
        return now.columns.first { $0.id == id }?.name ?? column
    }
}

private extension DiagramMark {
    init(_ kind: DesignEdit.Kind) {
        self = switch kind {
        case .added: .added
        case .changed: .changed
        case .removed: .removed
        }
    }
}

private extension DiagramColumn {
    init(_ column: ColumnDesign, isForeignKey: Bool) {
        self.init(
            name: column.name, type: column.type, isNullable: column.isNullable && !column.isPrimaryKey, isPrimaryKey: column.isPrimaryKey,
            isForeignKey: isForeignKey
        )
    }
}

private extension ForeignKeyDesign.Pair {
    var planned: ForeignKeyConstraint.Pair {
        .init(column: column, referencedColumn: referencedColumn.isEmpty ? nil : referencedColumn)
    }
}

extension ForeignKeyDesign {
    /// Whether there is enough of it for a line.
    fileprivate var isDrawn: Bool { !referencedTable.isEmpty && pairs.contains { !$0.column.isEmpty } }

    /// Whether this is the design of a key of `table` that was read.
    func isSame(as key: ForeignKeyConstraint, in table: TableDesign) -> Bool {
        if let constraintName, let name = key.name { return constraintName == name }
        return referencedTable == key.target.name && (referencedSchema ?? table.database) == key.target.database
            && pairs.map(\.planned) == key.pairs
    }
}

private extension ForeignKeyConstraint {
    /// The same key between tables and columns that get other names.
    func with(source: TableRef? = nil, target: TableRef? = nil, pairs: [Pair]) -> ForeignKeyConstraint {
        ForeignKeyConstraint(
            source: source ?? self.source, target: target ?? self.target, name: name, ordinal: ordinal, pairs: pairs, onDelete: onDelete,
            onDeleteColumns: onDeleteColumns, onUpdate: onUpdate, isEnforced: isEnforced, isValidated: isValidated,
            matchesPeriod: matchesPeriod, match: match, attributes: attributes
        )
    }
}
