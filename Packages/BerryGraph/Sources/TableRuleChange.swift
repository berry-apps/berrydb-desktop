import BerryDriverKit
import Foundation

/// One constraint, foreign key, index, column or view query that differs
/// between two readings of the rules of a table or view, or the options of
/// the table or view itself.
public struct TableRuleChange: Codable, Equatable, Sendable {
    public enum Part: String, Codable, Sendable, CaseIterable {
        case primaryKey = "primary_key", unique, check, exclusion
        case foreignKey = "foreign_key", index, column
        case viewQuery = "view_query"
        case table
    }

    /// Raw values are snake_case, as every enumerated value the MCP tools
    /// return is.
    public enum Kind: String, Codable, Sendable {
        case added, changed, removed
    }

    /// One property, named as in `TableRules`. A side without a value has
    /// none.
    public struct Fact: Codable, Equatable, Sendable {
        public let name: String
        public let before: String?
        public let after: String?
        /// True when the server did not give the later value, which can then
        /// be the one before or another.
        public let isUnreadable: Bool?
        /// Whether the values are the parts of an index and one of them is an
        /// expression. Not written out: the values say it where they are given.
        var holdsExpression = false

        enum CodingKeys: String, CodingKey {
            case name, before, after
            case isUnreadable = "unreadable"
        }
    }

    public let part: Part
    public let kind: Kind
    public let name: String?
    /// The columns of a foreign key and what they refer to, in key order.
    public let relation: String?
    /// Those that differ, or all of a part that was added or removed.
    public let facts: [Fact]

    /// What changed from `old` to `new`. A value that was not given in one of
    /// them is not compared: the account lost or got the right to see it,
    /// which is no change of the schema. It is listed as unreadable beside
    /// something that did change.
    ///
    /// Two databases can differ in what one database does not count as a
    /// change: with `names`, that a constraint or an index of the same shape
    /// has another name, with `comments`, the comment of a column or of the
    /// table or view itself, with `validity`, that the server does not use an index, and with `options`,
    /// those of the table or view. In one database an unused index is mostly
    /// one that is being built, and rules stored by an earlier version of the
    /// app have no options. `made` has the names each server chose: two of
    /// them are no difference, and are given beside another one. `validity` tells
    /// what the server does not use, enforce or has not validated, also beside
    /// a side that does not know it. `options`
    /// also takes in the type of a column that only the rules have.
    /// `engine` is that of the server that wrote the texts, which decides what
    /// a quote or a bracket is in the query of a view, and nil where it is not
    /// known. `nameCase` is for names the engine takes for one, which are
    /// those that `folded` makes equal.
    static func all(
        from old: TableRules, to new: TableRules, on engine: SchemaSnapshot.Engine? = nil, names: Bool = false,
        comments: Bool = false, validity: Bool = false, options: Bool = false,
        made: (old: ServerNames, new: ServerNames) = (ServerNames(), ServerNames()),
        nameCase: NameCase = .counts, folded: @escaping (String) -> String = { $0.lowercased() }
    ) -> [TableRuleChange] {
        let hidden = Set((old.unknown ?? []) + (new.unknown ?? []))
        func constraints(_ rules: TableRules, _ names: ServerNames) -> [Item] {
            rules.constraints.filter { $0.kind != .check || !hidden.contains("checks") }
                .map { Item($0).named(names.constraints, tellsOff: validity) }
        }
        func indexes(_ rules: TableRules, _ names: ServerNames) -> [Item] {
            rules.indexes.map { Item($0, validity: validity).named(names.constraints, tellsOff: validity) }
        }
        func keys(_ rules: TableRules, _ names: ServerNames) -> [Item] { rules.foreignKeys.map { Item($0).named(names.foreignKeys, tellsOff: validity) } }
        var changes: [TableRuleChange] = []
        if !hidden.contains("constraints") {
            changes += compare(constraints(old, made.old), constraints(new, made.new), names: names, nameCase, folded)
        }
        if !hidden.contains("foreign_keys") {
            changes += compare(keys(old, made.old), keys(new, made.new), names: names, nameCase, folded)
        }
        if !hidden.contains("indexes") {
            changes += compare(indexes(old, made.old), indexes(new, made.new), names: names, nameCase, folded)
        }
        if !hidden.contains("columns") { changes += compareColumns(old.columns, new.columns, comments: comments, declared: options) }
        changes += compareQueries(old, new, on: engine)
        var facts: [Fact] = []
        if options, !hidden.contains("options"), old.options != new.options {
            facts.append(Fact(
                name: "options", before: old.options?.joined(separator: ", "), after: new.options?.joined(separator: ", "),
                isUnreadable: nil
            ))
        }
        if comments, !hidden.contains("comment"), let was = old.comment, let now = new.comment, was != now {
            func given(_ text: String) -> String? { text.isEmpty ? nil : text }
            facts.append(Fact(name: "comment", before: given(was), after: given(now), isUnreadable: nil))
        }
        if !facts.isEmpty { changes.append(TableRuleChange(part: .table, kind: .changed, name: nil, relation: nil, facts: facts)) }
        return changes.contains(where: \.isChange) ? changes : []
    }

    /// What it means that two names differ in upper and lower case only.
    enum NameCase {
        /// They are the names of two things.
        case counts
        /// They are one name, and the difference is listed.
        case listed
        case ignored
    }

    /// The facts whose values are texts of the schema's author.
    private static let texts: Set<String> = ["definition", "expression", "filter"]

    /// The same change without the text of checks, view queries, expressions
    /// and index conditions, which can say more of a business than names and
    /// types. That they differ is still told. What may be given is decided as
    /// in `TableRules.withoutTexts`.
    public var withoutTexts: TableRuleChange {
        let isKey = part == .primaryKey || part == .unique
        func holdsText(_ fact: Fact) -> Bool {
            let values = [fact.before, fact.after].compactMap { $0 }
            if fact.name == "properties" { return values.contains { TableRules.holdsText(property: $0) } }
            if isKey, fact.name == "definition" { return !values.allSatisfy(TableRules.isPlain) }
            return fact.holdsExpression || Self.texts.contains(fact.name)
        }
        let facts = facts.map { fact in
            guard holdsText(fact) else { return fact }
            return Fact(name: fact.name, before: nil, after: nil, isUnreadable: fact.isUnreadable)
        }
        return TableRuleChange(part: part, kind: kind, name: name, relation: relation, facts: facts)
    }

    /// False when all that differs is what the server did not give.
    var isChange: Bool { kind != .changed || facts.contains { $0.isUnreadable != true } }

    /// What `relation` says of a key: `(a, b) -> t (c, d)`.
    static func relation(of key: TableRules.ForeignKey) -> String { Item.relation(of: key) }

    /// Whether it is a foreign key that joins other columns than before.
    var isAnotherKey: Bool {
        part == .foreignKey && (kind != .changed || facts.contains { $0.name == "columns" || $0.name == "references" })
    }

    // MARK: - Pairs

    /// Two items are the same one when they have the same name and shape, else
    /// the same shape, else the same name: a constraint is often changed by
    /// dropping it and adding another, under a name the server may choose.
    private static func compare(
        _ old: [Item], _ new: [Item], names: Bool, _ nameCase: NameCase, _ folded: @escaping (String) -> String
    ) -> [TableRuleChange] {
        var before = old
        var pairs: [(old: Item, new: Item)] = []
        var after = new
        var keys: [(Item) -> String?] = [
            { item in item.pairing.map { "\(item.part) \($0) \(item.shape)" } },
            { $0.shape.isEmpty ? nil : "\($0.part) \($0.shape)" },
            { item in item.pairing.map { "\(item.part) \($0)" } },
        ]
        if nameCase != .counts { keys.append { item in item.pairing.map { "\(item.part) \(folded($0))" } } }
        for key in keys {
            after = after.filter { item in
                guard let text = key(item), let place = before.firstIndex(where: { key($0) == text }) else { return true }
                pairs.append((before.remove(at: place), item))
                return false
            }
        }
        let changed = pairs.compactMap { pair -> TableRuleChange? in
            let change = pair.new.change(from: pair.old)
            guard names, pair.old.name != pair.new.name else { return change }
            if pair.old.isNamedByServer, pair.new.isNamedByServer, change?.isChange != true { return change }
            if nameCase == .ignored, pair.old.name.map(folded) == pair.new.name.map(folded) { return change }
            let name = Fact(name: "name", before: pair.old.name, after: pair.new.name, isUnreadable: nil)
            return TableRuleChange(
                part: pair.new.part, kind: .changed, name: pair.new.name, relation: pair.new.relation,
                facts: [name] + (change?.facts ?? [])
            )
        }
        return changed + after.map { $0.whole(.added) } + before.map { $0.whole(.removed) }
    }

    /// Only columns with something to tell are listed, so one that is missing
    /// on a side has none of the facts there.
    private static func compareColumns(
        _ old: [TableRules.Column], _ new: [TableRules.Column], comments: Bool, declared: Bool
    ) -> [TableRuleChange] {
        func comment(_ name: String, _ columns: [TableRules.Column]) -> String? { columns.first { $0.name == name }?.comment }
        let before = Dictionary(old.map { ($0.name, Item($0, declared: declared)) }, uniquingKeysWith: { first, _ in first })
        let after = Dictionary(new.map { ($0.name, Item($0, declared: declared)) }, uniquingKeysWith: { first, _ in first })
        let names = new.map(\.name) + old.map(\.name).filter { after[$0] == nil }
        return names.compactMap { name in
            let plain = Item(TableRules.Column(name: name), declared: declared)
            let change = (after[name] ?? plain).change(from: before[name] ?? plain)
            guard comments else { return change }
            let (was, now) = (comment(name, old), comment(name, new))
            guard was != now else { return change }
            let fact = Fact(name: "comment", before: was, after: now, isUnreadable: nil)
            return TableRuleChange(part: .column, kind: .changed, name: name, relation: nil, facts: (change?.facts ?? []) + [fact])
        }
    }

    /// A query that is written with other spaces or line breaks is the same,
    /// and so is one whose view was made by another form of the statement, or
    /// that an upgraded PostgreSQL writes in another way.
    private static func compareQueries(_ old: TableRules, _ new: TableRules, on engine: SchemaSnapshot.Engine?) -> [TableRuleChange] {
        func words(_ query: String) -> [String] {
            let tokens = engine?.tokens(in: query) ?? CatalogToken.all(in: query)
            return ViewStatement(tokens).map { $0.comments + $0.body.map(\.text) } ?? tokens.map(\.text)
        }
        guard let before = old.viewText else { return [] }
        /// Between two databases the texts are levelled already, and the
        /// releases are not among the rules.
        func isRespelled(_ after: String) -> Bool {
            guard engine == .postgres else { return false }
            let spelling = ComparableSpelling(engine: .postgres, ignored: [])
            let (source, target) = (spelling.spelled(before, isQuery: true), spelling.spelled(after, isQuery: true))
            return SpelledText.levelled(source: source, target: target, by: (old.viewRelease, new.viewRelease)) != nil
        }
        if let after = new.viewText {
            guard words(before) != words(after), !isRespelled(after) else { return [] }
        } else if new.unknown?.contains("view_text") != true {
            return []
        }
        let fact = Fact(
            name: "definition", before: before, after: new.viewText, isUnreadable: new.viewText == nil ? true : nil
        )
        return [TableRuleChange(part: .viewQuery, kind: .changed, name: nil, relation: nil, facts: [fact])]
    }
}

/// A part of the rules as text, so that parts of every sort are compared in
/// one way.
private struct Item {
    typealias Fact = TableRuleChange.Fact

    let part: TableRuleChange.Part
    let name: String?
    /// The name it is found by on the other side.
    private(set) var pairing: String?
    private(set) var isNamedByServer = false
    private var tellsOff = false
    var relation: String?
    /// What makes it another item than its neighbours, apart from its name.
    let shape: String
    private var facts: [(name: String, value: String?)]
    /// The names of facts without a value because the server did not give it.
    private var unknown: Set<String>
    /// Whether "columns" lists an expression.
    private var isOnExpression = false

    /// Nil in these also means that the engine has nothing of the kind, which
    /// is not worth a word.
    ///
    /// A type of its own is listed only where the definition has less, so one
    /// that is missing on a side was not read there, or the definition differs
    /// too.
    private static let quiet: Set<String> = ["enforced", "validated", "method", "valid", "exact_type"]

    private static let states: Set<String> = ["enforced", "validated"]

    init(_ constraint: TableRules.Constraint) {
        part = switch constraint.kind {
        case .primaryKey: .primaryKey
        case .unique: .unique
        case .check: .check
        case .exclusion: .exclusion
        }
        name = constraint.name
        shape = [constraint.columns.map(Self.list), constraint.definition].compactMap { $0 }.joined(separator: " ")
        facts = [("columns", constraint.columns.map(Self.list)), ("definition", constraint.definition)]
        facts += Self.state(isEnforced: constraint.isEnforced, isValidated: constraint.isValidated)
        unknown = Self.unknown(constraint.unknown, in: facts)
    }

    init(_ key: TableRules.ForeignKey) {
        part = .foreignKey
        name = key.name
        let target = Self.target(of: key)
        shape = Self.relation(of: key)
        relation = shape
        facts = [("columns", Self.list(key.columns)), ("references", target), ("on_delete", key.onDelete), ("on_update", key.onUpdate)]
        facts += Self.state(isEnforced: key.isEnforced, isValidated: key.isValidated)
        unknown = Self.unknown(["references", "on_delete", "on_update"], in: facts)
    }

    private static func target(of key: TableRules.ForeignKey) -> String? {
        key.referencedTable.map { table in
            "\(key.referencedSchema.map { "\($0)." } ?? "")\(table) (\(list(key.referencedColumns)))"
        }
    }

    static func relation(of key: TableRules.ForeignKey) -> String { "(\(list(key.columns))) -> \(target(of: key) ?? "?")" }

    init(_ index: TableRules.Index, validity: Bool) {
        part = .index
        name = index.name
        shape = Self.list(index.parts.map { [$0.text, $0.options].compactMap { $0 }.joined(separator: " ") })
        facts = [
            ("columns", shape),
            ("unique", index.isUnique ? "true" : nil), ("method", index.method),
            ("included", index.included.map(Self.list)), ("filter", index.filter),
            ("properties", index.properties.map(Self.list)),
        ]
        isOnExpression = index.parts.contains { $0.isExpression == true }
        unknown = Self.unknown(index.unknown, in: facts)
        if validity { facts.append(("valid", String(index.isValid != false))) }
    }

    /// Without the comment, which does not change what the column means.
    init(_ column: TableRules.Column, declared: Bool) {
        part = .column
        name = column.name
        shape = ""
        facts = [
            ("collation", column.collation), ("generation", column.generation?.rawValue), ("expression", column.expression),
            ("identity", column.identity), ("on_update", column.onUpdate), ("invisible", column.isInvisible == true ? "true" : nil),
            ("exact_type", column.exactType),
        ]
        if declared { facts.append(("type", column.declared)) }
        unknown = Self.unknown(column.unknown, in: facts)
    }

    /// - Parameters:
    ///   - made: the names the server chose, as in `ServerNames`.
    ///   - tellsOff: whether "not enforced" and "not validated" are told
    ///     beside a side that does not know it.
    func named(_ made: [String: String], tellsOff: Bool) -> Item {
        var item = self
        item.tellsOff = tellsOff
        item.pairing = ServerNames.pairing(name, made)
        item.isNamedByServer = name.map { made[$0] != nil } ?? false
        return item
    }

    private static func list(_ names: [String]) -> String { names.joined(separator: ", ") }

    private static func state(isEnforced: Bool?, isValidated: Bool?) -> [(name: String, value: String?)] {
        [("enforced", isEnforced.map(String.init)), ("validated", isValidated.map(String.init))]
    }

    private static func unknown(_ names: [String]?, in facts: [(name: String, value: String?)]) -> Set<String> {
        let missing = facts.filter { $0.value == nil }.map(\.name)
        return quiet.union(names ?? []).intersection(missing)
    }

    func change(from old: Item) -> TableRuleChange? {
        let differing: [Fact] = zip(old.facts, facts).compactMap { before, after in
            let isOff = tellsOff && Self.states.contains(after.name) && (before.value == "false" || after.value == "false")
            guard before.value != after.value, isOff || !old.unknown.contains(before.name) else { return nil }
            let isUnreadable = !isOff && unknown.contains(after.name)
            if isUnreadable, Self.quiet.contains(after.name) { return nil }
            return Fact(
                name: after.name, before: before.value, after: after.value, isUnreadable: isUnreadable ? true : nil,
                holdsExpression: after.name == "columns" && (isOnExpression || old.isOnExpression)
            )
        }
        return differing.isEmpty ? nil : make(.changed, differing)
    }

    func whole(_ kind: TableRuleChange.Kind) -> TableRuleChange {
        make(kind, facts.compactMap { fact in
            // Enforced, validated and used is what everybody expects.
            if Self.quiet.contains(fact.name), fact.value == nil || fact.value == "true" { return nil }
            let isUnreadable = unknown.contains(fact.name)
            guard fact.value != nil || isUnreadable && kind == .added else { return nil }
            return Fact(
                name: fact.name, before: kind == .removed ? fact.value : nil, after: kind == .added ? fact.value : nil,
                isUnreadable: isUnreadable ? true : nil, holdsExpression: fact.name == "columns" && isOnExpression
            )
        })
    }

    private func make(_ kind: TableRuleChange.Kind, _ facts: [Fact]) -> TableRuleChange {
        TableRuleChange(part: part, kind: kind, name: name, relation: relation, facts: facts)
    }
}
