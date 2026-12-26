import BerryDriverKit
import BerryStore
import Foundation

/// What differs between the schemas of two databases, object by object.
///
/// It is worked out from two snapshots and nothing else, so a side can as
/// well be a past version or a file. In every change `before` is the source
/// and `after` the target: `removed` is only in the source, `added` only in
/// the target.
public struct SchemaComparison: Sendable, Equatable {
    public enum Side: String, Sendable, CaseIterable { case source, target }

    /// Differences a person can leave out.
    public enum Ignorable: String, Codable, Sendable, CaseIterable {
        case columnOrder = "column_order", comments, collation
        /// The names of constraints and indexes that are otherwise the same.
        case names
    }

    /// A table or column that a person says has another name in the target.
    public struct Rename: Codable, Sendable, Hashable {
        /// The schema of the table in the source.
        public let schema: String?
        /// The name of the table in the source.
        public let table: String
        /// Nil when the table itself has another name.
        public let column: String?
        /// The name in the target.
        public let target: String

        public init(schema: String?, table: String, column: String? = nil, target: String) {
            self.schema = schema
            self.table = table
            self.column = column
            self.target = target
        }
    }

    /// What a comparison is made with, and what a saved one keeps.
    public struct Settings: Codable, Sendable, Equatable {
        /// Nil for all. One on each side are compared with each other
        /// whatever they are called.
        public var sourceSchemas: [String]?
        public var targetSchemas: [String]?
        public var ignored: Set<Ignorable>
        public var renames: Set<Rename>
        /// Those that were offered and are none.
        public var declined: Set<Rename>

        public init(
            sourceSchemas: [String]? = nil, targetSchemas: [String]? = nil, ignored: Set<Ignorable> = [],
            renames: Set<Rename> = [], declined: Set<Rename> = []
        ) {
            self.sourceSchemas = sourceSchemas
            self.targetSchemas = targetSchemas
            self.ignored = ignored
            self.renames = renames
            self.declined = declined
        }
    }

    /// Something one side did not give, so that it is not known whether it
    /// differs.
    public struct Gap: Sendable, Hashable {
        public let side: Side
        /// The column, constraint or index, or nil for the object.
        public let part: String?
        /// Named as in `TableRules`, or nil for all of it.
        public let fact: String?
    }

    public enum Outcome: String, Sendable, CaseIterable {
        case onlyInSource, onlyInTarget, different
        /// No difference was found, and something could not be compared.
        case notCompared
        case equal
    }

    public struct Entry: Sendable, Equatable, Identifiable {
        /// The key in the source, or in the target for what is only there.
        public let id: SchemaObjectKey
        public let source: SchemaSnapshot.Object?
        public let target: SchemaSnapshot.Object?
        public let outcome: Outcome
        /// Nil when nothing in it differs.
        public let definition: SchemaDefinitionDiff?
        public let rules: [TableRuleChange]
        public let gaps: [Gap]
        /// Renames to offer, with this entry's table as the one in the source.
        public let suggestions: [Rename]

        public func object(_ side: Side) -> SchemaSnapshot.Object? { side == .source ? source : target }

        /// Its name in the target when a rename was confirmed.
        public var targetName: String? {
            guard let source, let target, source.key.name != target.key.name else { return nil }
            return target.key.name
        }
    }

    public enum Failure: Error, Equatable {
        case differentEngines(SchemaSnapshot.Engine, SchemaSnapshot.Engine)
    }

    /// By schema and name.
    public let entries: [Entry]
    /// The schemas of different names that were compared with each other.
    public let schemaPair: SchemaPair?

    public struct SchemaPair: Sendable, Equatable {
        public let source: String
        public let target: String
    }

    /// Whether everything on both sides was read. Without that there can be
    /// differences beyond those listed.
    public var isComplete: Bool { entries.allSatisfy { $0.gaps.isEmpty || $0.source == nil || $0.target == nil } }

    public func count(_ outcome: Outcome) -> Int { entries.filter { $0.outcome == outcome }.count }

    public var differences: Int { count(.onlyInSource) + count(.onlyInTarget) + count(.different) }

    // MARK: - Working it out

    public init(source: SchemaSnapshot, target: SchemaSnapshot, settings: Settings = Settings()) throws {
        guard source.engine == target.engine else { throw Failure.differentEngines(source.engine, target.engine) }
        let pair = Self.pair(source, target, settings)
        schemaPair = pair
        let matching = Matching(engine: source.engine, pair: pair, settings: settings)
        var targets = Dictionary(
            target.objects.map { (matching.place(ofTarget: $0.key), $0) }, uniquingKeysWith: { first, _ in first }
        )
        var entries: [Entry] = []
        for object in source.objects {
            try Task.checkCancellation()
            entries.append(matching.entry(object, targets.removeValue(forKey: matching.place(ofSource: object.key))))
        }
        for object in target.objects where targets[matching.place(ofTarget: object.key)] != nil {
            entries.append(matching.entry(nil, object))
        }
        entries = matching.offeringTableRenames(in: entries)
        self.entries = entries.sorted { one, other in
            let (first, second) = (one.id, other.id)
            if first.database != second.database { return (first.database ?? "") < (second.database ?? "") }
            return first.name == second.name ? first.kind < second.kind : first.name < second.name
        }
    }

    /// The two schemas to compare although their names differ.
    private static func pair(_ source: SchemaSnapshot, _ target: SchemaSnapshot, _ settings: Settings) -> SchemaPair? {
        let areChosen = settings.sourceSchemas?.count == 1 && settings.targetSchemas?.count == 1
        let schemas: ([String], [String]) = areChosen
            ? (settings.sourceSchemas ?? [], settings.targetSchemas ?? []) : (source.schemas, target.schemas)
        guard areChosen || source.engine.schemaIsDatabase, schemas.0.count == 1, schemas.1.count == 1,
              let one = schemas.0.first, let other = schemas.1.first, one != other else { return nil }
        return SchemaPair(source: one, target: other)
    }
}

/// How the objects of two snapshots are matched and compared.
private struct Matching {
    typealias Comparison = SchemaComparison

    /// Where an object belongs, whichever side it is on. Names are compared
    /// by their characters, as `spelledOut` writes them.
    struct Place: Hashable {
        let schema: String
        let name: String
        let kind: String
    }

    let pair: Comparison.SchemaPair?
    let settings: Comparison.Settings
    let source: ComparableSpelling
    let target: ComparableSpelling

    init(engine: SchemaSnapshot.Engine, pair: Comparison.SchemaPair?, settings: Comparison.Settings) {
        self.pair = pair
        self.settings = settings
        source = ComparableSpelling(engine: engine, ignored: settings.ignored, ownSchema: pair?.source)
        var target = ComparableSpelling(engine: engine, ignored: settings.ignored, ownSchema: pair?.target)
        func schema(_ rename: Comparison.Rename) -> String? { rename.schema == pair?.source ? pair?.target ?? rename.schema : rename.schema }
        let tables = settings.renames.filter { $0.column == nil }
        target.tables = tables.map { ComparableSpelling.TableRename(schema: schema($0), here: $0.target, name: $0.table) }
        target.columns = settings.renames.compactMap { rename -> ComparableSpelling.ColumnRename? in
            guard let column = rename.column else { return nil }
            let table = tables.first { $0.schema == rename.schema && $0.table == rename.table }?.target ?? rename.table
            return ComparableSpelling.ColumnRename(schema: schema(rename), table: table, here: rename.target, name: column)
        }
        self.target = target
    }

    func place(ofSource key: SchemaObjectKey) -> Place {
        Place(schema: (key.database ?? "").spelledOut, name: key.name.spelledOut, kind: key.kind)
    }

    func place(ofTarget key: SchemaObjectKey) -> Place {
        let schema = key.database == pair?.target ? pair?.source ?? key.database : key.database
        return Place(
            schema: (schema ?? "").spelledOut, name: target.table(schema: key.database, key.name).spelledOut, kind: key.kind
        )
    }

    func entry(_ one: SchemaSnapshot.Object?, _ other: SchemaSnapshot.Object?) -> Comparison.Entry {
        let gaps = (one.map { Self.gaps(in: $0, .source) } ?? []) + (other.map { Self.gaps(in: $0, .target) } ?? [])
        let id = one?.key ?? other?.key ?? SchemaObjectKey(database: nil, name: "", kind: "table")
        func make(
            _ outcome: Comparison.Outcome, _ definition: SchemaDefinitionDiff? = nil, _ rules: [TableRuleChange] = [],
            _ suggestions: [Comparison.Rename] = []
        ) -> Comparison.Entry {
            Comparison.Entry(
                id: id, source: one, target: other, outcome: outcome, definition: definition, rules: rules, gaps: gaps,
                suggestions: suggestions
            )
        }
        guard let one else { return make(.onlyInTarget) }
        guard let other else { return make(.onlyInSource) }

        let (oldRules, newRules) = (source.rules(one), target.rules(other))
        var covered = ComparableSpelling.Covered()
        if let oldRules, let newRules {
            covered.indexes = true
            covered.keys = oldRules.unknown?.contains("constraints") != true && newRules.unknown?.contains("constraints") != true
            covered.defaults = source.unreadDefaults(of: one).union(target.unreadDefaults(of: other))
        }
        var definition: SchemaDefinitionDiff?
        var suggestions: [Comparison.Rename] = []
        if let old = source.definition(one, without: covered), let new = target.definition(other, without: covered) {
            let diff = SchemaDefinition.diff(from: old, to: new).ignoringOrder(settings.ignored.contains(.columnOrder))
            if !diff.isEmpty { definition = diff }
            suggestions = columnRenames(in: diff, old, new, of: one.key)
        }
        var rules: [TableRuleChange] = []
        if let oldRules, let newRules {
            let all = TableRuleChange.all(
                from: oldRules, to: newRules, names: !settings.ignored.contains(.names), comments: !settings.ignored.contains(.comments)
            )
            let oneSided = Set((definition?.columnsAdded ?? []) + (definition?.columnsRemoved ?? []))
            // A column that is on one side only is reported as such.
            let changes = all.filter { !($0.part == .column && $0.name.map(oneSided.contains) == true) }
            rules = covered.keys ? Self.withoutIndexesOfConstraints(changes) : changes
        }
        let isDifferent = definition != nil || !rules.isEmpty
        let unchanged: Comparison.Outcome = gaps.isEmpty ? .equal : .notCompared
        return make(isDifferent ? .different : unchanged, definition, rules, suggestions)
    }

    /// A primary key or unique constraint and the index the server keeps for
    /// it are one thing with one name. What only the index has, such as its
    /// order or its type, stays. SQLite makes up the name of such an index
    /// (https://www.sqlite.org/fileformat2.html#intschema).
    private static func withoutIndexesOfConstraints(_ all: [TableRuleChange]) -> [TableRuleChange] {
        let changes = all.filter { !($0.part == .index && $0.name?.hasPrefix("sqlite_autoindex_") == true) }
        let kinds: Set<TableRuleChange.Part> = [.primaryKey, .unique, .exclusion]
        let keys = changes.filter { kinds.contains($0.part) }
        guard !keys.isEmpty else { return changes }
        return changes.compactMap { change -> TableRuleChange? in
            guard change.part == .index, let key = keys.first(where: { $0.name == change.name && $0.kind == change.kind }) else {
                return change
            }
            guard change.kind == .changed else { return nil }
            let known = Set(key.facts.map(\.name)).union(["unique"])
            let facts = change.facts.filter { !known.contains($0.name) }
            guard !facts.isEmpty else { return nil }
            return TableRuleChange(part: .index, kind: .changed, name: change.name, relation: nil, facts: facts)
        }
    }

    // MARK: - What was not read

    private static func gaps(in object: SchemaSnapshot.Object, _ side: Comparison.Side) -> [Comparison.Gap] {
        func gap(_ part: String?, _ fact: String?) -> Comparison.Gap { .init(side: side, part: part, fact: fact) }
        guard object.unread == nil, object.definition != nil else { return [gap(nil, nil)] }
        guard let rules = object.rules else { return [gap(nil, "rules")] }
        var gaps = (rules.unknown ?? []).map { gap(nil, $0) }
        if object.key.kind == SchemaObjectKind.view.rawValue, rules.viewText == nil, rules.unknown?.contains("view_text") != true {
            gaps.append(gap(nil, "view_text"))
        }
        for column in rules.columns { gaps += (column.unknown ?? []).map { gap(column.name, $0) } }
        for constraint in rules.constraints { gaps += (constraint.unknown ?? []).map { gap(constraint.name, $0) } }
        for index in rules.indexes { gaps += (index.unknown ?? []).map { gap(index.name, $0) } }
        for key in rules.foreignKeys {
            let name = key.name ?? key.columns.joined(separator: ", ")
            if key.referencedTable == nil { gaps.append(gap(name, "references")) }
            if key.onDelete == nil { gaps.append(gap(name, "on_delete")) }
            if key.onUpdate == nil { gaps.append(gap(name, "on_update")) }
        }
        return gaps
    }

    // MARK: - Renames to offer

    /// A column of the source and one of the target that are on one side
    /// only and have the same type, nullability and default. Of several the
    /// one with the most similar name.
    private func columnRenames(
        in diff: SchemaDefinitionDiff, _ old: SchemaDefinition, _ new: SchemaDefinition, of table: SchemaObjectKey
    ) -> [Comparison.Rename] {
        guard !diff.columnsRemoved.isEmpty, !diff.columnsAdded.isEmpty else { return [] }
        let gone = Set(diff.columnsRemoved)
        let come = Set(diff.columnsAdded)
        var free = new.columns.filter { come.contains($0.name) }
        var renames: [Comparison.Rename] = []
        for column in old.columns where gone.contains(column.name) {
            let alike = free.filter { other in
                let rename = Comparison.Rename(schema: table.database, table: table.name, column: column.name, target: other.name)
                return other.type == column.type && other.nullable == column.nullable && other.defaultValue == column.defaultValue
                    && !settings.declined.contains(rename)
            }
            let ranked = alike.map { (column: $0, likeness: Self.likeness($0.name, column.name)) }
            guard let best = ranked.max(by: { $0.likeness < $1.likeness }) else { continue }
            // Two columns of one type are common; without a likeness of the
            // names only the last pair that is left says something.
            guard best.likeness >= 0.4 || (gone.count == 1 && come.count == 1) else { continue }
            free.removeAll { $0.name == best.column.name }
            renames.append(.init(schema: table.database, table: table.name, column: column.name, target: best.column.name))
        }
        return renames
    }

    /// The pairs of tables beyond which none is looked for: two databases
    /// that have nothing in common would take long and give nothing.
    private static let mostPairs = 40_000

    func offeringTableRenames(in entries: [Comparison.Entry]) -> [Comparison.Entry] {
        func columns(_ object: SchemaSnapshot.Object?) -> Set<String> { Set((object?.definition?.columns ?? []).map(\.name)) }
        let here = entries.indices.filter { entries[$0].outcome == .onlyInSource }
        var there = entries.indices.filter { entries[$0].outcome == .onlyInTarget }.map { ($0, columns(entries[$0].target)) }
        guard !here.isEmpty, !there.isEmpty, here.count * there.count <= Self.mostPairs else { return entries }
        var result = entries
        for index in here {
            let entry = entries[index]
            let own = columns(entry.source)
            let schema = place(ofSource: entry.id).schema
            var best: (place: Int, name: String, share: Double)?
            for (place, other) in there.enumerated() {
                let key = entries[other.0].id
                guard key.kind == entry.id.kind, self.place(ofTarget: key).schema == schema else { continue }
                let share = Double(own.intersection(other.1).count) / Double(max(1, own.union(other.1).count))
                let rename = Comparison.Rename(schema: entry.id.database, table: entry.id.name, target: key.name)
                guard share >= 0.7, share > best?.share ?? 0, !settings.declined.contains(rename) else { continue }
                // Tables of one or two columns are alike by chance.
                guard own.count > 2 || Self.likeness(key.name, entry.id.name) >= 0.4 else { continue }
                best = (place, key.name, share)
            }
            guard let best else { continue }
            there.remove(at: best.place)
            let rename = Comparison.Rename(schema: entry.id.database, table: entry.id.name, target: best.name)
            result[index] = Comparison.Entry(
                id: entry.id, source: entry.source, target: nil, outcome: .onlyInSource, definition: nil, rules: [],
                gaps: entry.gaps, suggestions: [rename]
            )
        }
        return result
    }

    /// The share of letter pairs two names have in common, from 0 to 1.
    private static func likeness(_ one: String, _ other: String) -> Double {
        func pairs(_ name: String) -> Set<String> {
            let letters = Array(name.lowercased().filter { $0.isLetter || $0.isNumber })
            guard letters.count > 1 else { return Set(letters.map(String.init)) }
            return Set((1..<letters.count).map { String([letters[$0 - 1], letters[$0]]) })
        }
        let (first, second) = (pairs(one), pairs(other))
        guard !first.isEmpty, !second.isEmpty else { return 0 }
        return 2 * Double(first.intersection(second).count) / Double(first.count + second.count)
    }
}

extension SchemaDefinitionDiff {
    fileprivate func ignoringOrder(_ isIgnored: Bool) -> SchemaDefinitionDiff {
        guard isIgnored, columnsReordered else { return self }
        return SchemaDefinitionDiff(
            columnsAdded: columnsAdded, columnsRemoved: columnsRemoved, columnsChanged: columnsChanged, columnsReordered: false,
            indexesAdded: indexesAdded, indexesRemoved: indexesRemoved, indexesChanged: indexesChanged
        )
    }
}
