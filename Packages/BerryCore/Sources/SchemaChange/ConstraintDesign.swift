import BerryDriverKit
import Foundation

/// A primary key or a unique constraint as a schema change describes it.
public struct KeySpec: Sendable, Hashable {
    /// Nil on MySQL and MariaDB, whose primary key has no name of its own, and
    /// when the server is to choose one.
    public var name: String?
    public var columns: [String]
    public var isPrimary: Bool
    /// On SQL Server: whether the rows are kept in the order of the key. Nil
    /// leaves it to the server.
    public var isClustered: Bool?
    /// The constraint as the server writes it, without its name, when it is
    /// more than its columns.
    public var wording: String?

    public init(name: String? = nil, columns: [String], isPrimary: Bool = false, isClustered: Bool? = nil) {
        self.name = name
        self.columns = columns
        self.isPrimary = isPrimary
        self.isClustered = isClustered
    }
}

/// A check of a table as a schema change describes it.
public struct CheckSpec: Sendable, Hashable {
    /// Nil when the server is to choose one.
    public var name: String?
    /// What stands between the parentheses of CHECK.
    public var condition: String
    /// What follows the condition, such as `NOT VALID`.
    public var attributes: String?

    public init(name: String? = nil, condition: String) {
        self.name = name
        self.condition = condition
    }
}

/// The constraint an index belongs to, on an engine that drops and renames
/// such an index only through it.
public struct IndexConstraint: Sendable, Hashable {
    public enum Kind: Sendable, Hashable { case primaryKey, unique, exclusion }

    public var kind: Kind
    /// As in `KeySpec`.
    public var isClustered: Bool?
    public var wording: String?
    /// Whether the server is to choose the name of a new one.
    public var isNamedByServer = false

    public init(kind: Kind, isClustered: Bool? = nil) {
        self.kind = kind
        self.isClustered = isClustered
    }
}

extension DriverID {
    /// Whether the keys and checks of a table that is there can be changed,
    /// given that they were read.
    public var changesConstraints: Bool { [.postgres, .mysql, .sqlserver].contains(self) }

    /// Whether a unique constraint is more than its index.
    public var hasUniqueConstraints: Bool { [.postgres, .sqlserver].contains(self) }
}

public struct CheckDesign: Sendable, Equatable, Identifiable {
    public var id = UUID()
    /// Empty when the server is to choose one, and for a check that is a part
    /// of its column.
    public var name: String
    /// What stands between the parentheses of CHECK, for an existing check in
    /// the server's own words.
    public var condition: String
    /// As in `TableCheck`.
    public var ownColumn: String?
    public var extras: [String] = []
    /// As in `TableCheck`.
    public var obstacle: String?
    /// As in `CheckSpec`, for a new check.
    public var attributes: String?
    /// False when the server has the check and did not give its text.
    public var isRead = true

    public init(id: UUID = UUID(), name: String = "", condition: String = "") {
        self.id = id
        self.name = name
        self.condition = condition
    }

    init(_ check: TableCheck) {
        self.init(name: check.name ?? "", condition: check.condition ?? "")
        ownColumn = check.ownColumn
        extras = check.extras
        obstacle = check.obstacle
        isRead = check.condition != nil
    }

    var spec: CheckSpec {
        var spec = CheckSpec(name: name.isBlank ? nil : name, condition: condition.trimmingCharacters(in: .whitespacesAndNewlines))
        spec.attributes = attributes
        return spec
    }

    /// Whether the condition ends where CHECK does. A parenthesis too many, a
    /// semicolon or a comment to the end of the line would make something
    /// else of the statement.
    func isOneCondition(on driver: DriverID) -> Bool {
        var depth = 0
        for token in CatalogToken.all(in: condition, readsBackslashes: driver == .mysql, readsArrays: driver == .postgres) {
            if token.kind == .comment || token.text == ";" { return false }
            if token.text == "(" { depth += 1 }
            if token.text == ")" { depth -= 1 }
            if depth < 0 { return false }
        }
        return depth == 0 && !condition.isBlank
    }
}

/// What a table's primary key is beyond the flags of its columns, and who
/// refers to the table. An edit leaves it as it was read.
public struct KeyFacts: Sendable, Equatable {
    public struct Reference: Sendable, Hashable {
        public let table: TableRef
        /// Those of this table that the foreign key names.
        public let columns: Set<String>

        public init(table: TableRef, columns: Set<String>) {
            self.table = table
            self.columns = columns
        }
    }

    /// Nil for a table without one.
    public var primaryKey: KeySpec?
    /// As in `IndexDesign`.
    public var primaryKeyExtras: [String]? = []
    /// The foreign keys to this table, its own among them. Nil when they were
    /// not read.
    public var references: [Reference]? = []

    public init(primaryKey: KeySpec? = nil, primaryKeyExtras: [String]? = [], references: [Reference]? = []) {
        self.primaryKey = primaryKey
        self.primaryKeyExtras = primaryKeyExtras
        self.references = references
    }
}

extension TableDesign {
    /// Marks the indexes that belong to a constraint and reads what a change
    /// of a key or a check has to know.
    /// - Parameter properties: what `TableRulesReading.indexProperties` says.
    mutating func takeConstraints(
        _ rules: TableRules, properties: [String: [String]]?, of ref: TableRef, from reader: any TableCheckReading
    ) async throws {
        let read = try await Self.orNil { try await reader.checks(of: ref, in: rules) } ?? nil
        checks = read?.map { CheckDesign($0) }
        var facts = KeyFacts()
        for constraint in rules.constraints where constraint.kind != .check {
            guard let name = constraint.name else { continue }
            let index = rules.indexes.first { $0.name == name }
            let form = Self.form(of: constraint, method: index?.method)
            let extras = Self.extras(of: constraint, index: index, properties: properties?[name], isRead: properties != nil)
            if constraint.kind == .primaryKey {
                facts.primaryKey = KeySpec(
                    name: reader.hasUniqueConstraints ? name : nil, columns: constraint.columns ?? [], isPrimary: true,
                    isClustered: form.isClustered
                )
                facts.primaryKeyExtras = extras
            } else if !reader.hasUniqueConstraints {
                continue
            }
            for place in indexes.indices where indexes[place].name == name {
                indexes[place].constraint = form
                indexes[place].extras = extras
            }
        }
        // An account can be shown the flag of a column and not the key.
        guard Set(facts.primaryKey?.columns ?? []) == Set(columns.filter(\.isPrimaryKey).map(\.name)) else { return }
        let keys = try await Self.orNil { try await reader.foreignKeyConstraints(.touching([ref])) }
        facts.references = keys.flatMap { keys in
            let own = keys.filter { $0.target.name == ref.name && (ref.database == nil || $0.target.database == ref.database) }
            // Another column of this table can be referred to as well.
            guard own.allSatisfy(\.isWhole) else { return nil }
            return own.map { KeyFacts.Reference(table: $0.source, columns: Set($0.pairs.compactMap(\.referencedColumn))) }
        }
        self.keys = facts
    }

    private static func form(of constraint: TableRules.Constraint, method: String?) -> IndexConstraint {
        let kind: IndexConstraint.Kind = switch constraint.kind {
        case .primaryKey: .primaryKey
        case .exclusion: .exclusion
        case .unique, .check: .unique
        }
        let isClustered: Bool? = switch method?.uppercased() {
        case "CLUSTERED": true
        case "NONCLUSTERED": false
        default: nil
        }
        return IndexConstraint(kind: kind, isClustered: isClustered)
    }

    /// Those of its index but for what `KeySpec` holds, and what follows the
    /// columns in the constraint's own text, such as DEFERRABLE.
    private static func extras(
        of constraint: TableRules.Constraint, index: TableRules.Index?, properties: [String]?, isRead: Bool
    ) -> [String]? {
        guard isRead, var extras = index?.extras(and: properties ?? []) else { return nil }
        extras.removeAll { $0.uppercased() == "CLUSTERED" }
        if let text = constraint.definition, let end = text.lastIndex(of: ")") {
            let rest = text[text.index(after: end)...].trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty { extras.append(rest) }
        }
        return extras
    }
}

// MARK: - Comparing

/// The changes of the primary key and the checks between a table's design and
/// an edited copy of it.
struct ConstraintComparison {
    struct Result {
        var dropped: [SchemaChange] = []
        var renamed: [SchemaChange] = []
        var added: [SchemaChange] = []
        var blocked: [BlockedEdit] = []
    }

    let original: TableDesign
    let edited: TableDesign
    let driver: DriverID
    /// The table by the name it has, and by the one it gets.
    let table: TableRef
    let renamedTable: TableRef
    /// What each column of the edited design is called once every change has
    /// run.
    let finalNames: [UUID: String]

    // MARK: The primary key

    private static func keyColumns(of design: TableDesign) -> [UUID] { design.columns.filter(\.isPrimaryKey).map(\.id) }

    func primaryKey() -> Result {
        var result = Result()
        guard driver.changesConstraints, let keys = original.keys else { return result }
        let before = Self.keyColumns(of: original)
        let after = Self.keyColumns(of: edited)
        // The designer has flags only; a whole key can also have other names
        // or another order of the same columns.
        let wanted = edited.keys?.primaryKey.flatMap { $0 == keys.primaryKey ? nil : $0 }
        guard Set(before) != Set(after) || wanted != nil else { return result }
        if let old = keys.primaryKey, var renamed = wanted, Set(before) == Set(after), let from = old.name, let to = renamed.name {
            renamed.name = from
            if renamed == old {
                result.renamed = [.renameConstraint(renamedTable, from: from, to: to)]
                return result
            }
        }
        let name = keys.primaryKey?.name ?? "PRIMARY KEY"
        func block(_ reason: BlockedEdit.Reason) {
            result.blocked.append(BlockedEdit(subject: .primaryKey, name: name, reason: reason))
        }
        if let old = keys.primaryKey {
            switch referencing(old.columns) {
            case nil: block(.keyUnread)
            case let tables? where !tables.isEmpty: block(.keyReferenced(by: tables))
            default: break
            }
            // One that is only removed loses nothing that was wanted.
            if !after.isEmpty, keys.primaryKeyExtras != [] {
                block(keys.primaryKeyExtras.map { BlockedEdit.Reason.keyHas($0) } ?? .keyUnread)
            }
            result.dropped = [.dropKey(table, old)]
        }
        let columns = inOrder(after, of: wanted ?? keys.primaryKey, in: wanted == nil ? original : edited)
        if driver == .mysql, let column = numberedColumn(notLedBy: columns.first) { block(.numbersRows(column)) }
        guard !after.isEmpty, result.blocked.isEmpty else { return result }
        var spec = KeySpec(
            name: (wanted ?? keys.primaryKey)?.name, columns: columns.compactMap { finalNames[$0] }, isPrimary: true,
            isClustered: (wanted ?? keys.primaryKey)?.isClustered
        )
        spec.wording = wanted?.wording
        result.added = [.addKey(renamedTable, spec)]
        // MySQL does both in one statement after the renames, when another
        // table can have the old name.
        if driver == .mysql, let old = keys.primaryKey { result.dropped = [.dropKey(renamedTable, old)] }
        return result
    }

    /// The columns that stay keep their order, and the new ones follow in the
    /// order of the table.
    private func inOrder(_ ids: [UUID], of old: KeySpec?, in design: TableDesign) -> [UUID] {
        let byName = Dictionary(design.columns.map { ($0.name, $0.id) }, uniquingKeysWith: { first, _ in first })
        let kept = (old?.columns ?? []).compactMap { byName[$0] }.filter { ids.contains($0) }
        return kept + ids.filter { !kept.contains($0) }
    }

    /// InnoDB refuses an AUTO_INCREMENT column that no index begins with
    /// (https://dev.mysql.com/doc/refman/8.4/en/innodb-auto-increment-handling.html).
    private func numberedColumn(notLedBy first: UUID?) -> String? {
        let leading = Set(edited.indexes.filter { $0.constraint?.kind != .primaryKey }.compactMap(\.columns.first))
        let numbered = edited.columns.first { column in
            guard column.id != first, column.definition?.text?.clauses.contains(where: { $0.kind == .other("AUTO_INCREMENT") }) == true
            else { return false }
            // An index can still hold the name from before the edit.
            let before = original.columns.first { $0.id == column.id }?.name
            return !leading.contains(column.name) && !leading.contains(before ?? column.name)
        }
        return numbered?.name
    }

    /// The tables with a foreign key to these columns, which the server needs
    /// a key for. Nil when they were not read. A key of the table itself
    /// counts as long as the edit keeps it.
    func referencing(_ columns: [String]) -> [String]? {
        guard let references = original.keys?.references else { return nil }
        let names: [String] = references.compactMap { reference in
            // InnoDB takes any index that begins with the columns
            // (https://dev.mysql.com/doc/refman/8.4/en/create-table-foreign-keys.html).
            let used = driver == .mysql ? Set(columns.prefix(reference.columns.count)) : Set(columns)
            guard reference.columns == used else { return nil }
            let isNear = original.database == nil || reference.table.database == original.database
            if isNear, reference.table.name == original.name, !keepsOwnKey(to: reference.columns) { return nil }
            guard !isNear, let schema = reference.table.database else { return reference.table.name }
            return "\(schema).\(reference.table.name)"
        }
        return Array(Set(names)).sorted()
    }

    private func keepsOwnKey(to columns: Set<String>) -> Bool {
        let kept = Set(edited.foreignKeys.map(\.id))
        return original.foreignKeys.contains { key in
            let isOwn = key.referencedTable == original.name && (key.referencedSchema ?? original.database) == original.database
            return isOwn && kept.contains(key.id) && Set(key.pairs.map(\.referencedColumn)) == columns
        }
    }

    // MARK: Checks

    func checks() -> Result {
        var result = Result()
        guard driver.changesConstraints, let after = edited.checks, let before = original.checks else { return result }
        let originals = Dictionary(before.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for check in after {
            func block(_ reason: BlockedEdit.Reason) {
                let name = originals[check.id].map(Self.title) ?? check.name
                result.blocked.append(BlockedEdit(subject: .check(check.id), name: name, reason: reason))
            }
            guard let old = originals[check.id] else {
                if check.isOneCondition(on: driver) { result.added.append(.addCheck(renamedTable, check.spec)) } else { block(.incomplete) }
                continue
            }
            // A check on a removed column is among `columnUses`.
            guard check.name != old.name || check.condition != old.condition else { continue }
            if let reason = Self.obstacle(to: old) {
                block(reason)
            } else if check.name.isBlank || !check.isOneCondition(on: driver) {
                block(.incomplete)
            } else if check.condition == old.condition, driver != .mysql {
                result.renamed.append(.renameConstraint(renamedTable, from: old.name, to: check.name))
            } else if let obstacle = old.obstacle {
                block(.checkHas([obstacle]))
            } else if !old.extras.isEmpty {
                block(.checkHas(old.extras))
            } else {
                result.dropped.append(.dropCheck(table, old.spec))
                result.added.append(.addCheck(renamedTable, check.spec))
            }
        }
        let kept = Set(after.map(\.id))
        for check in before where !kept.contains(check.id) {
            if let reason = Self.obstacle(to: check) {
                result.blocked.append(BlockedEdit(subject: .check(check.id), name: Self.title(check), reason: reason))
            } else {
                result.dropped.append(.dropCheck(table, check.spec))
            }
        }
        return result
    }

    private static func title(_ check: CheckDesign) -> String { check.ownColumn ?? check.name }

    private static func obstacle(to check: CheckDesign) -> BlockedEdit.Reason? {
        if check.ownColumn != nil { return .checkOfColumn }
        return check.isRead ? nil : .checkUnread
    }
}

extension TableDesign {
    /// The part of `hasSameDefinition` that is about the primary key and the
    /// checks. Who refers to the table is left to the server.
    func hasSameConstraints(as other: TableDesign) -> Bool {
        guard keys?.primaryKey == other.keys?.primaryKey, keys?.primaryKeyExtras == other.keys?.primaryKeyExtras,
              (keys == nil) == (other.keys == nil), checks?.count == other.checks?.count else { return false }
        func facts(_ design: TableDesign) -> Set<TableCheck> {
            Set((design.checks ?? []).map { check in
                var fact = TableCheck(
                    name: check.name, condition: check.isRead ? check.condition : nil, ownColumn: check.ownColumn,
                    extras: check.extras
                )
                fact.obstacle = check.obstacle
                return fact
            })
        }
        return facts(self) == facts(other)
    }
}
