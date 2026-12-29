import BerryCore
import BerryDiagram
import BerryDriverKit
import BerryStore
import Foundation

/// The checks that need the structure of a database and no statistics. They
/// ask no server, so the recorded schema and one that was just read give the
/// same findings.
enum CatalogChecks {
    /// In the order of the checks, and for each by table and name, whatever
    /// the order of the snapshot is.
    /// Throws `CancellationError` alone.
    ///
    /// - Parameter checks: The ones to make, or nil for all. The search for
    ///   likely relationships compares the names of all tables and takes about
    ///   as long as all the others, so on a large schema a caller can put it
    ///   off.
    static func run(
        on snapshot: SchemaSnapshot, dialect: (any SQLDialect)?, checks: Set<Finding.Check.Known>? = nil
    ) throws -> (found: [Finding], gaps: [FindingGap]) {
        let checker = CatalogChecker(snapshot, dialect: dialect)
        var result = CatalogChecker.Result()
        let steps: [(checks: Set<Finding.Check.Known>, make: (inout CatalogChecker.Result) throws -> Void)] = [
            ([.constraintOff, .constraintUnchecked], checker.constraints), ([.indexBroken], checker.brokenIndexes),
            ([.noPrimaryKey], checker.primaryKeys), ([.likelyRelationship], checker.likelyRelationships),
            ([.keyTypeDiffers], checker.keyTypes), ([.referenceCycle], checker.cycles),
            ([.indexRepeated], checker.repeatedIndexes), ([.foreignKeyUnindexed], checker.unindexedKeys),
        ]
        for step in steps where checks.map({ !$0.isDisjoint(with: step.checks) }) ?? true { try step.make(&result) }
        // Two foreign keys of SQLite over the same columns have one place.
        var known: Set<Finding.ID> = []
        func isAsked(_ check: Finding.Check) -> Bool { checks.map { asked in check.known.map(asked.contains) ?? false } ?? true }
        return (
            result.found.filter { isAsked($0.check) && known.insert($0.id).inserted }, result.gaps.filter { isAsked($0.check) }
        )
    }

    /// The findings without the likely relationships that a person decided, so
    /// that a decision does not make the checks run again. A confirmed target
    /// also answers for the other guesses about its column, unless `snapshot`
    /// does not have it: the guess can then be its new name.
    ///
    /// `decided` is how many were left out. Say it beside an empty list, which
    /// would otherwise look as if nothing had been found.
    static func withoutDecided(
        _ found: [Finding], _ decisions: RelationshipDecisions, in snapshot: SchemaSnapshot
    ) -> (open: [Finding], decided: Int) {
        var schema = AnnotatedSchema(snapshot)
        let open = found.filter { finding in
            guard case .likelyRelationship(let table, let referenced) = finding.detail, let column = finding.place.column else { return true }
            let child = TableRef(database: finding.table.database, name: finding.table.name)
            let confirmed = decisions.target(of: [column], in: child).flatMap { schema.spelled($0) }
            return confirmed == nil
                && !decisions.isRejected(RelationshipTarget(table: table, columns: [referenced]), for: [column], in: child)
        }
        return (open: open, decided: found.count - open.count)
    }
}

struct CatalogChecker {
    struct Result {
        var found: [Finding] = []
        var gaps: [FindingGap] = []
    }

    struct Table {
        let object: SchemaSnapshot.Object
        let ref: TableRef
        /// Empty where they were not read, which `knows` tells.
        let columns: [SchemaDefinition.Column]
        let rules: TableRules
        private let unknown: Set<String>

        init(_ object: SchemaSnapshot.Object) {
            self.object = object
            ref = TableRef(database: object.key.database, name: object.key.name)
            columns = object.definition?.columns ?? []
            rules = object.rules ?? TableRules()
            unknown = object.unrecorded.union(object.rules?.unknown ?? [])
        }

        /// Whether the rules hold all of `parts`, named as in
        /// `TableRules.unknown`.
        func knows(_ parts: [String]) -> Bool {
            object.definition != nil && (parts.isEmpty || object.rules != nil) && unknown.isDisjoint(with: parts)
        }

        /// Whether a type is only the name of one, without its length.
        func isCut(_ type: String) -> Bool { unknown.contains("type_length") && !RecordedSchemaReader.isWholeType(type) }

        func place(_ column: String? = nil) -> SchemaAnnotation.Place { .init(object: object.key, column: column) }
    }

    private let engine: SchemaSnapshot.Engine
    private let readAt: Date
    private let dialect: (any SQLDialect)?
    private let names: NameRule
    /// Without the views, by name.
    private let tables: [Table]
    private let byName: PlaceIndex<Table>
    /// Without the views.
    private let snapshot: SchemaSnapshot

    init(_ snapshot: SchemaSnapshot, dialect: (any SQLDialect)?) {
        engine = snapshot.engine
        readAt = snapshot.readAt
        self.dialect = dialect
        names = NameRule(snapshot)
        let objects = snapshot.objects.filter { $0.key.kind == SchemaObjectKind.table.rawValue }
            .sorted { ($0.key.name, $0.key.database ?? "") < ($1.key.name, $1.key.database ?? "") }
        tables = objects.map(Table.init)
        var byName = PlaceIndex<Table>(names)
        for table in tables { byName.insert(table, at: table.object.key.parts) }
        self.byName = byName
        self.snapshot = SchemaSnapshot(
            engine: snapshot.engine, version: snapshot.version, readAt: snapshot.readAt, schemas: snapshot.schemas, objects: objects,
            facts: snapshot.facts
        )
    }

    /// Looks at every table that has what the check needs, and counts the
    /// others. `look` also says whether it could look at all of the table.
    private func check(
        _ check: Finding.Check.Known, needs parts: [String], into result: inout Result,
        _ look: (Table) -> (found: [Finding], isWhole: Bool)
    ) throws {
        var failure: (words: String, tables: Int)?, notGiven = 0, notAsked = 0
        func leaveOut(_ table: Table) {
            if table.rules.isBeyondLooks == true, table.object.definition != nil { notAsked += 1 } else { notGiven += 1 }
        }
        for table in tables {
            try Task.checkCancellation()
            switch table.object.unread {
            case .refused(let words)?, .failed(let words)?:
                failure = (failure?.words ?? words, (failure?.tables ?? 0) + 1)
                continue
            case .noAnswer?, nil: break
            }
            guard table.knows(parts) else {
                leaveOut(table)
                continue
            }
            let (found, isWhole) = look(table)
            result.found += found.sorted { ($0.place.column ?? "") < ($1.place.column ?? "") }
            if !isWhole { leaveOut(table) }
        }
        if let failure { result.gaps.append(FindingGap(check: .init(check), reason: .failed(failure.words), tables: failure.tables)) }
        if notGiven > 0 { result.gaps.append(FindingGap(check: .init(check), reason: .notGiven, tables: notGiven)) }
        if notAsked > 0 {
            result.gaps.append(FindingGap(check: .init(check), reason: .overLimit(TableLooks.most), tables: notAsked))
        }
    }

    /// Of what stands in the catalog.
    private var recorded: Evidence { Evidence(count: .exact, source: .catalog, readAt: readAt) }
    /// Of what only the names and the types say.
    private var concluded: Evidence { Evidence(count: .estimate, source: .names, readAt: readAt) }

    /// Equal for equal texts, and in the form that a file takes. The name of
    /// the index or constraint that a finding is about is never one of them:
    /// one that was only renamed would look like another one, and what a
    /// person answered about it would be asked again.
    static func mark(_ texts: [String?]) -> String {
        ContentHash.fnv1a64(texts.map { ($0 ?? "").spelledOut }.joined(separator: TableRef.separator))
    }

    // MARK: Constraints

    private enum Constraint {
        case key(TableRules.ForeignKey), rule(TableRules.Constraint)

        var kind: TableRules.Constraint.Kind? {
            switch self {
            case .key: nil
            case .rule(let rule): rule.kind
            }
        }

        /// Nil where it is not known.
        var isEnforced: Bool? {
            switch self {
            case .key(let key): key.isEnforced
            case .rule(let rule): rule.isEnforced ?? Self.fallback(rule)
            }
        }

        var isValidated: Bool? {
            switch self {
            case .key(let key): key.isValidated
            case .rule(let rule): rule.isValidated ?? Self.fallback(rule)
            }
        }

        /// Only a check can be off. Nil says of the others that the engine
        /// enforces every one.
        private static func fallback(_ rule: TableRules.Constraint) -> Bool? { rule.kind == .check ? nil : true }

        func place(in table: SchemaObjectKey) -> SchemaAnnotation.Place {
            switch self {
            case .key(let key): .constraint(key.name, columns: key.columns, of: table)
            case .rule(let rule): .constraint(rule.name, columns: rule.columns ?? [], of: table)
            }
        }

        var mark: String? {
            switch self {
            case .key(let key):
                var texts: [String?] = [key.referencedSchema, key.referencedTable, key.onDelete, key.onUpdate]
                for column in key.columns + key.referencedColumns { texts.append(column) }
                return CatalogChecker.mark(texts)
            case .rule(let rule): return rule.definition.map { CatalogChecker.mark([$0]) }
            }
        }
    }

    private static func constraints(of table: Table) -> [Constraint] {
        table.rules.foreignKeys.map(Constraint.key) + table.rules.constraints.map(Constraint.rule)
    }

    func constraints(into result: inout Result) throws {
        let parts = ["constraints", "checks", "foreign_keys", "key_rules"]
        switch engine {
        case .postgres, .mysql, .sqlserver:
            try check(.constraintOff, needs: parts, into: &result) { table in
                let all = Self.constraints(of: table)
                let found = all.filter { $0.isEnforced == false }.map {
                    Finding(place: $0.place(in: table.object.key), detail: .constraintOff($0.kind), evidence: recorded, mark: $0.mark)
                }
                return (found, !all.contains { $0.isEnforced == nil })
            }
        // MariaDB has no constraint that is off, and SQLite has a setting of
        // the connection instead (https://www.sqlite.org/foreignkeys.html#fk_enable).
        case .mariadb, .sqlite:
            result.gaps.append(FindingGap(check: .constraintOff, reason: .engineHasNone))
        }
        switch engine {
        case .postgres, .sqlserver:
            try check(.constraintUnchecked, needs: parts, into: &result) { table in
                // One that is off is found above.
                let all = Self.constraints(of: table).filter { $0.isEnforced != false }
                let found = all.filter { $0.isValidated == false }.map {
                    Finding(place: $0.place(in: table.object.key), detail: .constraintUnchecked($0.kind), evidence: recorded, mark: $0.mark)
                }
                return (found, !all.contains { $0.isValidated == nil })
            }
        case .mysql, .mariadb, .sqlite:
            result.gaps.append(FindingGap(check: .constraintUnchecked, reason: .engineHasNone))
        }
    }

    // MARK: Indexes

    /// Without the name, see `mark(_:)`.
    static func definition(of index: TableRules.Index) -> [String?] {
        var texts: [String?] = [index.method, index.isUnique ? "UNIQUE" : nil, index.filter]
        for part in index.parts { texts += [part.text, part.isExpression == true ? "expression" : nil, part.options] }
        texts.append("INCLUDE")
        for column in (index.included ?? []).sorted() { texts.append(column) }
        return texts
    }

    func brokenIndexes(into result: inout Result) throws {
        switch engine {
        case .postgres, .sqlserver: break
        // `isValid` is false there for an index that the optimizer leaves out
        // on purpose, which goes on working
        // (https://dev.mysql.com/doc/refman/8.4/en/invisible-indexes.html).
        case .mysql, .mariadb, .sqlite:
            result.gaps.append(FindingGap(check: .indexBroken, reason: .engineHasNone))
            return
        }
        try check(.indexBroken, needs: ["indexes"], into: &result) { table in
            let found = table.rules.indexes.filter { $0.isValid == false }.map { index in
                Finding(
                    place: .index(index.name, of: table.object.key),
                    detail: .indexBroken(holdsRows: index.method?.hasPrefix("CLUSTERED") == true),
                    evidence: recorded, mark: Self.mark(Self.definition(of: index))
                )
            }
            return (found, true)
        }
    }

    func repeatedIndexes(into result: inout Result) throws {
        try check(.indexRepeated, needs: ["indexes", "constraints"], into: &result) { table in
            let found = IndexOverlap.repeated(in: table.rules).map { index, other, isSame in
                // Not for a unique index: a foreign key of another table can
                // rest on it
                // (https://www.postgresql.org/docs/current/catalog-pg-constraint.html,
                // `conindid`), which the rules of its own table do not say.
                let canGo = isSame && !index.isUnique
                let obstacle = canGo ? dropObstacle(in: table) : nil
                return Finding(
                    place: .index(index.name, of: table.object.key),
                    detail: .indexRepeated(by: other.name, isSame: isSame, obstacle: obstacle), evidence: recorded,
                    mark: Self.mark(Self.definition(of: index) + Self.definition(of: other)),
                    suggestedSQL: canGo && obstacle == nil ? dropSQL(for: index, of: table) : nil, suggestedFor: engine
                )
            }
            return (found, !table.rules.indexes.contains { $0.unknown != nil })
        }
    }

    /// What keeps an index that repeats another one from being dropped by its
    /// name alone. On MySQL and MariaDB all partitions have the indexes of the
    /// table (https://dev.mysql.com/doc/refman/8.4/en/partitioning-overview.html,
    /// https://mariadb.com/docs/server/server-usage/partitioning-tables/partitioning-overview,
    /// tried on MariaDB 11.8), so the statement drops the same index in each.
    private func dropObstacle(in table: Table) -> Finding.DropObstacle? {
        if !engine.schemaIsDatabase, table.rules.options?.contains(where: SchemaScriptItems.isPartitioning) == true { return .partitioned }
        if table.rules.tableKind == .memoryOptimized { return .memoryOptimized }
        return !table.knows(["options"]) || engine == .sqlserver && table.rules.tableKind == nil ? .notRead : nil
    }

    private func dropSQL(for index: TableRules.Index, of table: Table) -> String? {
        guard let dialect else { return nil }
        let plan = SchemaChangePlan(changes: [.dropIndex(table.ref, IndexSpec(name: index.name, columns: []))])
        let statements = try? engine.driver.schemaChangeEmitter?.statements(for: plan, dialect: dialect)
        return statements?.count == 1 ? statements?.first?.sql : nil
    }

    func unindexedKeys(into result: inout Result) throws {
        try check(.foreignKeyUnindexed, needs: ["foreign_keys", "indexes", "constraints"], into: &result) { table in
            var rules = table.rules
            // MySQL and MariaDB keep an index for every foreign key
            // (https://dev.mysql.com/doc/refman/8.4/en/create-table-foreign-keys.html),
            // so one that only the optimizer leaves out counts as well.
            if engine.schemaIsDatabase { for place in rules.indexes.indices { rules.indexes[place].isValid = nil } }
            // The server looks for the rows of a key only while it enforces it.
            let keys = rules.foreignKeys.filter { $0.isEnforced != false && !IndexAdvisor.isIndexed($0.columns, by: rules) }
            let found = keys.map { key in
                Finding(
                    place: .constraint(key.name, columns: key.columns, of: table.object.key),
                    detail: .foreignKeyUnindexed(
                        columns: key.columns, target: key.referencedTable.map { TableRef(database: key.referencedSchema, name: $0) }
                    ),
                    evidence: recorded, mark: Self.mark(key.columns), formerIDs: [IndexAdvisor.unindexedKeyID(of: key.columns, in: table.ref)]
                )
            }
            return (found, true)
        }
    }

    // MARK: Keys

    /// `found` where the table can have the key that is missed in it. On SQL
    /// Server only its kind tells, so without that nothing is said.
    private func whereAKeyFits(_ table: Table, _ found: [Finding]) -> (found: [Finding], isWhole: Bool) {
        guard engine == .sqlserver, !found.isEmpty else { return (found, true) }
        return switch table.rules.tableKind {
        case .ordinary?, .memoryOptimized?: (found, true)
        case .history?, .external?: ([], true)
        case nil: ([], false)
        }
    }

    func primaryKeys(into result: inout Result) throws {
        try check(.noPrimaryKey, needs: [], into: &result) { table in
            guard !table.columns.isEmpty, !table.columns.contains(where: \.primaryKey), !isVirtual(table) else { return ([], true) }
            // The rules name a key and no listed column is part of it, so not
            // all of the table was given.
            guard !table.rules.constraints.contains(where: { $0.kind == .primaryKey }) else { return ([], false) }
            // The server keeps indexes from this account, and that of a
            // primary key can be one of them.
            guard table.rules.unknown?.contains("indexes") != true else { return ([], false) }
            // Two rows can both have NULL, which most engines do not count as
            // equal, so such a column says nothing about one row.
            let filled = Set(table.columns.filter { !$0.nullable }.map(\.name))
            let knowsIndexes = table.knows(["indexes"])
            let unique = knowsIndexes ? table.rules.uniqueKeys(of: table.columns, on: engine).map(\.columns) : []
            let key = unique.filter { filled.isSuperset(of: $0) }
                .min { ($0.count, $0.joined(separator: ",")) < ($1.count, $1.joined(separator: ",")) }
            let finding = Finding(
                place: table.place(),
                detail: .noPrimaryKey(uniqueKey: key, isEveryColumnNullable: filled.isEmpty && listsEveryColumn(table)), evidence: recorded,
                // An answer was given for the unique key, if any.
                mark: knowsIndexes ? Self.mark(key ?? []) : nil,
                formerIDs: Insight.ids(rule: "schema.missing_pk", about: table.ref.name, in: table.ref.database)
            )
            return whereAKeyFits(table, [finding])
        }
    }

    /// False where the table can have a column that is not in `columns`, which
    /// can be one that is never empty. So it is taken to be wherever the
    /// account may not see everything (`SchemaSnapshot.seesEverything`), and
    /// SQLite has its generated columns in the rules alone
    /// (https://www.sqlite.org/pragma.html#pragma_table_info).
    private func listsEveryColumn(_ table: Table) -> Bool {
        guard snapshot.seesEverything != false, engine != .sqlite || table.knows(["columns"]) else { return false }
        let listed = Set(table.columns.map { names.folded(.column($0.name)) })
        return table.rules.columns.allSatisfy { listed.contains(names.folded(.column($0.name))) }
    }

    /// SQLite hands what a virtual table is declared with to its module and
    /// reads none of it (https://www.sqlite.org/lang_createvtab.html), so the
    /// lack of a key says nothing about the design of the table.
    private func isVirtual(_ table: Table) -> Bool {
        engine == .sqlite && table.rules.options?.first?.uppercased().hasPrefix("USING") == true
    }

    func likelyRelationships(into result: inout Result) throws {
        let model = GraphReader.StoredDiagram(of: snapshot).model
        // A finding is about one column. One of several that only refer
        // together would be shown as a reference of its own.
        let found = try LikelyRelationships.find(in: model, ofOneColumn: true)
        let likely = Dictionary(grouping: found.map(\.constraint)) { DiagramNodeID($0.source) }
        // Where the foreign keys are not known, one can be declared.
        try check(.likelyRelationship, needs: ["foreign_keys"], into: &result) { table in
            let found = (likely[DiagramNodeID(table.ref)] ?? []).compactMap { key -> Finding? in
                guard let pair = key.pairs.first, let referenced = pair.referencedColumn else { return nil }
                return Finding(
                    place: table.place(pair.column), detail: .likelyRelationship(target: key.target, column: referenced), evidence: concluded,
                    mark: Self.mark([key.target.database, key.target.name, referenced]),
                    formerIDs: Insight.ids(rule: "schema.hidden_fk", about: "\(table.ref.name).\(pair.column)", in: table.ref.database)
                )
            }
            return whereAKeyFits(table, found)
        }
    }

    func keyTypes(into result: inout Result) throws {
        // Nil for a name that is the key of several tables, such as `id`.
        var keys: [String: (table: Table, column: SchemaDefinition.Column)?] = [:]
        for table in tables {
            let primary = table.columns.filter(\.primaryKey)
            guard primary.count == 1, let column = primary.first else { continue }
            let name = names.folded(.column(column.name))
            keys.updateValue(keys[name] == nil ? (table, column) : nil, forKey: name)
        }
        try check(.keyTypeDiffers, needs: ["foreign_keys"], into: &result) { table in
            // Only a declared key looks a column up.
            let columns = table.rules.foreignKeys.isEmpty ? [:]
                : Dictionary(table.columns.map { (names.folded(.column($0.name)), $0) }, uniquingKeysWith: { first, _ in first })
            var found: [Finding] = [], declared: Set<String> = [], isWhole = true
            func compare(_ column: SchemaDefinition.Column, with key: SchemaDefinition.Column, of parent: Table, isDeclared: Bool) {
                switch isSameType(column.type, of: table, key.type, of: parent) {
                case true?: break
                // Every value of the key fits.
                case false? where isDeclared && Self.isLonger(column.type, than: key.type): break
                case nil: isWhole = false
                case false?:
                    found.append(Finding(
                        place: table.place(column.name),
                        detail: .keyTypeDiffers(type: column.type, key: parent.ref, keyColumn: key.name, keyType: key.type, isDeclared: isDeclared),
                        evidence: isDeclared ? recorded : concluded, mark: Self.mark([column.type, key.type])
                    ))
                }
            }
            for key in table.rules.foreignKeys {
                declared.formUnion(key.columns.map { names.folded(.column($0)) })
                let target = key.referencedTable.map { SchemaObjectKey(database: key.referencedSchema, name: $0, kind: table.object.key.kind) }
                guard let parent = target.flatMap({ byName[$0.parts] }), key.referencedColumns.count == key.columns.count else {
                    // SQLite takes a key to a table that does not exist
                    // (https://www.sqlite.org/foreignkeys.html#fk_schemacommands).
                    if engine != .sqlite { isWhole = false }
                    continue
                }
                for (own, other) in zip(key.columns, key.referencedColumns) {
                    let wanted = names.folded(.column(other))
                    guard let column = columns[names.folded(.column(own))],
                          let referenced = parent.columns.first(where: { names.folded(.column($0.name)) == wanted })
                    else {
                        isWhole = false
                        continue
                    }
                    compare(column, with: referenced, of: parent, isDeclared: true)
                }
            }
            let certain = found
            found = []
            for column in table.columns {
                let name = names.folded(.column(column.name))
                guard let key = keys[name] ?? nil, key.table.object.key != table.object.key, !declared.contains(name),
                      !LikelyRelationships.isGeneric(column.name) else { continue }
                compare(column, with: key.column, of: key.table, isDeclared: false)
            }
            let guessed = whereAKeyFits(table, found)
            return (certain + guessed.found, isWhole && guessed.isWhole)
        }
    }

    /// Whether two types are texts of one kind and only the first one takes
    /// longer values.
    private static func isLonger(_ type: String, than other: String) -> Bool {
        /// The length is nil where there is no limit.
        func parts(_ type: String) -> (name: String, length: Int?)? {
            let words = type.lowercased().split { "()".contains($0) }.map { $0.trimmingCharacters(in: .whitespaces) }
            guard let name = words.first, name.contains("char"), words.count <= 2 else { return nil }
            guard words.count == 2, words[1] != "max" else { return (name, nil) }
            return Int(words[1]).map { (name, $0) }
        }
        guard let one = parts(type), let other = parts(other), one.name == other.name, let limit = other.length else { return false }
        return one.length.map { $0 > limit } ?? true
    }

    /// Nil where not enough of a type is known.
    private func isSameType(_ one: String, of table: Table, _ other: String, of parent: Table) -> Bool? {
        // The type is any text there, and the affinity it stands for decides
        // what is stored.
        func isWithoutType(_ type: String) -> Bool { type.allSatisfy(\.isWhitespace) }
        if engine == .sqlite { return isWithoutType(one) || isWithoutType(other) || ColumnAffinity(one) == ColumnAffinity(other) }
        if table.isCut(one) || parent.isCut(other) {
            func name(_ type: String) -> String { type.prefix { $0 != "(" }.lowercased() }
            return name(one) == name(other) ? nil : false
        }
        return engine.isSameType(one, other)
    }

    func cycles(into result: inout Result) throws {
        var graph = SchemaGraph(), byID: [String: Table] = [:]
        for table in tables {
            byID[table.ref.spelledOut] = table
            graph.addNode(GraphNode(id: table.ref.spelledOut, kind: .table, name: table.ref.name, database: table.ref.database))
        }
        for table in tables where table.knows(["foreign_keys"]) {
            for key in table.rules.foreignKeys where key.isEnforced != false {
                guard let name = key.referencedTable else { continue }
                let target = SchemaObjectKey(database: key.referencedSchema, name: name, kind: table.object.key.kind)
                guard let parent = byName[target.parts] else { continue }
                graph.addEdge(GraphEdge(src: table.ref.spelledOut, dst: parent.ref.spelledOut, kind: .references))
            }
        }
        try Task.checkCancellation()
        // The table that has the finding is the first by name. A table is in
        // one of these groups at most.
        var groups: [SchemaObjectKey: [TableRef]] = [:]
        for cycle in graph.circularDependencies() {
            let members = cycle.compactMap { byID[$0] }.sorted { ($0.ref.name, $0.ref.database ?? "") < ($1.ref.name, $1.ref.database ?? "") }
            if let first = members.first { groups[first.object.key] = members.map(\.ref) }
        }
        try check(.referenceCycle, needs: ["foreign_keys"], into: &result) { table in
            let found = (groups[table.object.key].map { [$0] } ?? []).map { group in
                Finding(
                    place: table.place(), detail: .referenceCycle(group), evidence: recorded, mark: Self.mark(group.map(\.spelledOut)),
                    formerIDs: SchemaAnalyzer.cycleIDs(of: group)
                )
            }
            // A key whose target the account may not see can close a circle.
            return (found, !table.rules.foreignKeys.contains { $0.referencedTable == nil })
        }
    }
}

extension SchemaSnapshot.Engine {
    /// One whose statements the engine takes.
    var driver: DriverID {
        switch self {
        case .postgres: .postgres
        case .mysql, .mariadb: .mysql
        case .sqlserver: .sqlserver
        case .sqlite: .sqlite
        }
    }
}
