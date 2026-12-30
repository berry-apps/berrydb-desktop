import BerryDriverKit
import BerryStore

/// Spells the two sides of an object together, so that a text of one is read
/// beside its counterpart in the other. What is compared and what is shown
/// both come from here.
struct ComparablePair: Sendable, Equatable {
    typealias Shared = Set<SchemaComparison.SharedName>

    let source: ComparableSpelling
    let target: ComparableSpelling

    // MARK: - Columns and their types

    /// What becomes of the defaults that are kept back, by the names the
    /// columns are compared under.
    struct KeptBackDefaults {
        /// Of a column on both sides, where it is not known whether they
        /// differ.
        var open: Set<String> = []
        /// Those of them that a side keeps back, by its own names.
        var gaps: [SchemaComparison.Side: [String]] = [:]
        /// Compared by what is given of them.
        var partly: Set<String> = []
        /// Of a column on one side only.
        var single: Set<String> = []
    }

    func keptBackDefaults(_ one: SchemaSnapshot.Object?, _ other: SchemaSnapshot.Object?) -> KeptBackDefaults {
        let old = one.map(source.definedColumns) ?? [:]
        let new = other.map(target.definedColumns) ?? [:]
        let unread = (one.map(source.unreadDefaults) ?? []).union(other.map(target.unreadDefaults) ?? [])
        var found = KeptBackDefaults()
        for name in Set(old.keys).union(new.keys).sorted() {
            let (first, second) = (old[name], new[name])
            guard first?.isDefaultKeptBack == true || second?.isDefaultKeptBack == true else { continue }
            guard let first, let second else {
                found.single.insert(name)
                continue
            }
            // Whatever the one is, the other column has none, so they differ.
            if first.hasNoDefault || second.hasNoDefault, !unread.contains(name) { continue }
            guard !TableRules.areComparable(first.defaultValue, second.defaultValue) else {
                found.partly.insert(name)
                continue
            }
            found.open.insert(name)
            if first.isDefaultKeptBack { found.gaps[.source, default: []].append(first.name) }
            if second.isDefaultKeptBack { found.gaps[.target, default: []].append(second.name) }
        }
        return found
    }

    func definitions(
        _ one: SchemaSnapshot.Object?, _ other: SchemaSnapshot.Object?, without covered: ComparableSpelling.Covered
    ) -> (source: SchemaDefinition?, target: SchemaDefinition?, shared: Shared) {
        let old = one.flatMap { source.definition($0, without: covered) }
        let new = other.flatMap { target.definition($0, without: covered) }
        var speller = Speller(pair: self, one, other)
        let theirs = Dictionary((new?.columns ?? []).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var spelled: [String: SchemaDefinition.Column] = [:]
        let first = (old?.columns ?? []).map { column -> SchemaDefinition.Column in
            let match = theirs[column.name]
            let type = speller.type(column.type, match?.type)
            let value = speller.defaultValue(column.defaultValue, match?.defaultValue)
            if let match { spelled[column.name] = Self.column(match, type.target ?? match.type, value.target) }
            return Self.column(column, type.source ?? column.type, value.source)
        }
        let second = (new?.columns ?? []).map { column -> SchemaDefinition.Column in
            if let known = spelled[column.name] { return known }
            let type = speller.type(nil, column.type)
            return Self.column(column, type.target ?? column.type, speller.defaultValue(nil, column.defaultValue).target)
        }
        return (
            old.map { SchemaDefinition(columns: first, indexes: $0.indexes) },
            new.map { SchemaDefinition(columns: second, indexes: $0.indexes) }, speller.shared
        )
    }

    private static func column(_ column: SchemaDefinition.Column, _ type: String, _ value: String?) -> SchemaDefinition.Column {
        SchemaDefinition.Column(
            name: column.name, type: type, nullable: column.nullable, defaultValue: value, primaryKey: column.primaryKey
        )
    }

    // MARK: - Rules

    /// Whether the comments of the two themselves are compared. A side that an
    /// earlier version of the app read has none, which is no difference. For
    /// an object on one side only the other side as a whole decides:
    /// otherwise a new table that was accepted beside such a side would be
    /// another one as soon as its comment is read.
    func comparesComments(_ one: SchemaSnapshot.Object?, _ other: SchemaSnapshot.Object?) -> Bool {
        !source.ignored.contains(.comments) && source.tellsComment(of: one) && target.tellsComment(of: other)
    }

    func rules(
        _ one: SchemaSnapshot.Object?, _ other: SchemaSnapshot.Object?
    ) -> (source: TableRules?, target: TableRules?, shared: Shared) {
        let (old, new) = (one.flatMap(source.rules), other.flatMap(target.rules))
        var first = old ?? TableRules()
        var second = new ?? TableRules()
        // A baseline knows what was accepted by a mark of these rules.
        first.leaveOutWhatIsNoDifference()
        second.leaveOutWhatIsNoDifference()
        if !comparesComments(one, other) {
            first.leaveOutComment()
            second.leaveOutComment()
        }
        var speller = Speller(pair: self, one, other)
        speller.spellColumns(&first.columns, &second.columns)
        speller.spell(&first.constraints, &second.constraints)
        speller.spell(&first.indexes, &second.indexes)
        if source.engine == .sqlite { alignParents(&first.foreignKeys, &second.foreignKeys) }
        if let one = ViewStatement(first.viewText), let other = ViewStatement(second.viewText), one.head != other.head {
            let head = "CREATE VIEW \(one.name)"
            (first.viewText, second.viewText) = (one.text(head: head), other.text(head: head))
        }
        let query = speller.queries(first.viewText, second.viewText, by: (one?.rules?.viewRelease, other?.rules?.viewRelease))
        (first.viewText, second.viewText) = (query.source, query.target)
        return (old == nil ? nil : first, new == nil ? nil : second, speller.shared)
    }

    /// SQLite takes a key to a table that does not exist, and then tells the
    /// parent as the key spells it and no column where the key names none
    /// (https://www.sqlite.org/foreignkeys.html). The same key reads otherwise
    /// where its parent is there.
    private func alignParents(_ one: inout [TableRules.ForeignKey], _ other: inout [TableRules.ForeignKey]) {
        let folded = source.engine.folded
        func parent(_ key: TableRules.ForeignKey, _ primaryKeys: [String: [String]]) -> [String] {
            let table = folded(key.referencedTable ?? "")
            let columns = key.referencedColumns.isEmpty ? primaryKeys[table] ?? [] : key.referencedColumns
            return [table] + columns.map(folded)
        }
        for place in one.indices {
            let key = one[place]
            let wanted = parent(key, target.primaryKeys)
            let match = other.firstIndex { $0.columns == key.columns && parent($0, source.primaryKeys) == wanted }
            guard let match else { continue }
            let known = [key, other[match]].first { !$0.referencedColumns.isEmpty } ?? key
            one[place].referencedTable = known.referencedTable
            one[place].referencedColumns = known.referencedColumns
            other[match].referencedTable = known.referencedTable
            other[match].referencedColumns = known.referencedColumns
        }
    }
}

/// Spells the texts of one object and collects what both sides share.
private struct Speller {
    typealias Texts = (source: String?, target: String?)

    let source: ComparableSpelling
    let target: ComparableSpelling
    /// The names the columns of the object have in the source.
    let sourceNames: [String: String]
    let targetNames: [String: String]
    /// The names of constraints and indexes that the servers chose.
    let sourceMade: [String: String]
    let targetMade: [String: String]
    var shared: ComparablePair.Shared = []

    init(pair: ComparablePair, _ one: SchemaSnapshot.Object?, _ other: SchemaSnapshot.Object?) {
        source = pair.source
        target = pair.target
        sourceNames = one.map { pair.source.columnNames(of: $0.key) } ?? [:]
        targetNames = other.map { pair.target.columnNames(of: $0.key) } ?? [:]
        sourceMade = pair.source.serverNames(of: one).constraints
        targetMade = pair.target.serverNames(of: other).constraints
    }

    private func first(_ sql: String, isQuery: Bool = false, hasNames: Bool = true) -> SpelledText {
        source.spelled(sql, columns: isQuery ? [:] : sourceNames, isQuery: isQuery, hasNames: hasNames)
    }

    private func second(_ sql: String, isQuery: Bool = false, hasNames: Bool = true) -> SpelledText {
        target.spelled(sql, columns: isQuery ? [:] : targetNames, isQuery: isQuery, hasNames: hasNames)
    }

    mutating func texts(_ one: String?, _ other: String?, isQuery: Bool = false, hasNames: Bool = true) -> Texts {
        let own = one.map { first($0, isQuery: isQuery, hasNames: hasNames) }
        let theirs = other.map { second($0, isQuery: isQuery, hasNames: hasNames) }
        return texts(own, theirs)
    }

    private mutating func texts(_ one: SpelledText?, _ other: SpelledText?) -> Texts {
        guard let one, let other else { return (one?.alone, other?.alone) }
        let aligned = SpelledText.align(source: one, target: other)
        shared.formUnion(aligned.shared)
        return (aligned.source, aligned.target)
    }

    /// The queries of a view, each with the release that wrote it. Where only
    /// the spelling of two releases of PostgreSQL differs, both get the text
    /// of the source as its server wrote it, but for the schemas that every
    /// equal pair is shown without. Otherwise each keeps its own.
    mutating func queries(_ one: String?, _ other: String?, by releases: (source: String?, target: String?)) -> Texts {
        let own = one.map { first($0, isQuery: true) }
        let theirs = other.map { second($0, isQuery: true) }
        let plain = texts(own, theirs)
        guard source.engine == .postgres, plain.source != plain.target, let own, let theirs,
              let levelled = SpelledText.levelled(source: own, target: theirs, by: releases) else { return plain }
        shared.formUnion(levelled.shared)
        return (levelled.text, levelled.text)
    }

    mutating func type(_ one: String?, _ other: String?) -> Texts {
        source.typesHaveSchemas ? texts(one, other) : (one, other)
    }

    mutating func defaultValue(_ one: String?, _ other: String?) -> Texts {
        source.defaultsAreSQL ? texts(one, other, hasNames: source.defaultsHaveNames) : (one, other)
    }

    /// Only columns with something to tell are listed, so one can be missing
    /// on a side.
    mutating func spellColumns(_ one: inout [TableRules.Column], _ other: inout [TableRules.Column]) {
        let places = Dictionary(other.indices.map { (other[$0].name, $0) }, uniquingKeysWith: { first, _ in first })
        var paired: Set<Int> = []
        for place in one.indices {
            let match = places[one[place].name]
            let expression = texts(one[place].expression, match.flatMap { other[$0].expression })
            one[place].expression = expression.source
            if let match {
                other[match].expression = expression.target
                paired.insert(match)
            }
            guard source.collationsHaveSchemas else { continue }
            let collation = texts(one[place].collation, match.flatMap { other[$0].collation })
            one[place].collation = collation.source
            if let match { other[match].collation = collation.target }
        }
        for place in other.indices where !paired.contains(place) {
            other[place].expression = texts(nil, other[place].expression).target
            if source.collationsHaveSchemas { other[place].collation = texts(nil, other[place].collation).target }
        }
    }

    // MARK: Constraints and indexes

    /// The texts of a constraint or an index, by where they stand in it.
    private enum Slot: Hashable { case definition, filter, part(Int), options(Int) }

    private struct Item {
        /// By which it is paired.
        let name: String?
        let kind: TableRules.Constraint.Kind?
        var texts: [Slot: SpelledText]
    }

    mutating func spell(_ one: inout [TableRules.Constraint], _ other: inout [TableRules.Constraint]) {
        func item(_ constraint: TableRules.Constraint, _ made: [String: String], _ text: SpelledText?) -> Item {
            Item(name: ServerNames.pairing(constraint.name, made), kind: constraint.kind, texts: text.map { [.definition: $0] } ?? [:])
        }
        let old = one.map { constraint in item(constraint, sourceMade, constraint.definition.map { first($0) }) }
        let new = other.map { constraint in item(constraint, targetMade, constraint.definition.map { second($0) }) }
        let written = spell(old, new)
        for place in one.indices { one[place].definition = written.source[place][.definition] }
        for place in other.indices { other[place].definition = written.target[place][.definition] }
    }

    mutating func spell(_ one: inout [TableRules.Index], _ other: inout [TableRules.Index]) {
        let hasSchemas = source.collationsHaveSchemas
        func item(_ index: TableRules.Index, _ made: [String: String], _ spelled: (String) -> SpelledText) -> Item {
            var texts: [Slot: SpelledText] = [:]
            if let filter = index.filter { texts[.filter] = spelled(filter) }
            for (place, part) in index.parts.enumerated() {
                if part.isExpression == true { texts[.part(place)] = spelled(part.text) }
                if hasSchemas, let options = part.options { texts[.options(place)] = spelled(options) }
            }
            return Item(name: ServerNames.pairing(index.name, made), kind: nil, texts: texts)
        }
        func put(_ texts: [Slot: String], into index: inout TableRules.Index) {
            index.filter = texts[.filter]
            for place in index.parts.indices {
                let part = index.parts[place]
                index.parts[place] = TableRules.Index.Part(
                    texts[.part(place)] ?? part.text, isExpression: part.isExpression == true, options: texts[.options(place)] ?? part.options
                )
            }
        }
        let old = one.map { index in item(index, sourceMade, { first($0) }) }
        let new = other.map { index in item(index, targetMade, { second($0) }) }
        let written = spell(old, new)
        for place in one.indices { put(written.source[place], into: &one[place]) }
        for place in other.indices { put(written.target[place], into: &other[place]) }
    }

    /// Each item is read beside one of the other side: that of its name when
    /// the two agree, else any that agrees, else that of its name, else the
    /// next that is left. The names can be another on each side, and equal
    /// items have to get equal texts before they are compared. Two that do not
    /// agree keep the name of the schema: without it one could read like a
    /// third item, and that pair would pass for equal.
    private mutating func spell(_ one: [Item], _ other: [Item]) -> (source: [[Slot: String]], target: [[Slot: String]]) {
        var source = one.map { $0.texts.mapValues(\.alone) }
        var target = other.map { $0.texts.mapValues(\.alone) }
        var free = one.indices.filter { !one[$0].texts.isEmpty }
        var open = other.indices.filter { !other[$0].texts.isEmpty }
        let rules: [(Item, Item) -> Bool] = [
            { $0.name == $1.name && Self.agree($0, $1) }, { Self.agree($0, $1) },
            { $0.name == $1.name && $0.kind == $1.kind }, { $0.kind == $1.kind },
        ]
        for isPair in rules {
            free = free.filter { place in
                guard let index = open.firstIndex(where: { isPair(one[place], other[$0]) }) else { return true }
                let match = open.remove(at: index)
                for (slot, text) in one[place].texts {
                    guard let counterpart = other[match].texts[slot] else { continue }
                    let aligned = SpelledText.align(source: text, target: counterpart, keepsNames: true)
                    shared.formUnion(aligned.shared)
                    source[place][slot] = aligned.source
                    target[match][slot] = aligned.target
                }
                return false
            }
        }
        return (source, target)
    }

    private static func agree(_ one: Item, _ other: Item) -> Bool {
        guard one.kind == other.kind, one.texts.count == other.texts.count else { return false }
        return one.texts.allSatisfy { slot, text in
            other.texts[slot].map { SpelledText.align(source: text, target: $0).agrees } ?? false
        }
    }
}
