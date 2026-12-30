import BerryDriverKit
import BerryStore

/// What is done to two sides before they are compared when one of them is a
/// past version or a file: only what both can tell is left.
extension SchemaComparison {
    /// Writes both sides in the form of the history when one comes from there,
    /// and leaves out the schemas that a past version or a file does not cover.
    /// Two schemas that are compared under different names were chosen for it.
    static func align(_ source: inout SchemaSnapshot, _ target: inout SchemaSnapshot, _ settings: Settings) -> [Uncovered] {
        if source.origin == .history || target.origin == .history {
            source = source.asInHistory
            target = target.asInHistory
        }
        let areChosen = settings.sourceSchemas?.count == 1 && settings.targetSchemas?.count == 1
        guard !areChosen, pair(source, target, settings) == nil else { return [] }
        let missingInTarget = source.leaveOut(besides: target)
        let missingInSource = target.leaveOut(besides: source)
        var uncovered: [Uncovered] = []
        if !missingInSource.isEmpty { uncovered.append(Uncovered(side: .source, schemas: missingInSource)) }
        if !missingInTarget.isEmpty { uncovered.append(Uncovered(side: .target, schemas: missingInTarget)) }
        return uncovered
    }
}

extension SchemaSnapshot {
    func with(_ objects: [Object], of chosen: [String]? = nil) -> SchemaSnapshot {
        var snapshot = SchemaSnapshot(
            engine: engine, version: version, readAt: readAt, schemas: chosen ?? schemas, objects: objects, facts: facts
        )
        snapshot.origin = origin
        snapshot.limitedTo = chosen ?? limitedTo
        snapshot.unchecked = unchecked
        return snapshot
    }

    /// The part of a file that holds `chosen`, or all of it with nil. A schema
    /// that a file of the whole database does not have did not exist then; of
    /// one that another file does not cover nothing is known.
    public func limited(to chosen: [String]?) throws -> SchemaSnapshot {
        guard let chosen else { return self }
        let missing = limitedTo.map { covered in chosen.filter { !covered.contains($0) } } ?? []
        guard missing.isEmpty else { throw SchemaFile.Failure.schemasNotCovered(missing) }
        let wanted = Set(chosen)
        return with(objects.filter { $0.key.database.map(wanted.contains) ?? true }, of: chosen)
    }

    fileprivate var asInHistory: SchemaSnapshot {
        // Of SQL Server the history has the whole types, in the versions whose
        // rules were read with them. `alike` takes the shorter form of both
        // sides where one has no other.
        with(objects.map { $0.asInHistory(hasTypes: engine == .sqlserver) })
    }

    /// Returns the schemas whose objects were left out.
    fileprivate mutating func leaveOut(besides other: SchemaSnapshot) -> [String] {
        guard other.origin != .server, let covered = other.limitedTo.map(Set.init) else { return [] }
        let missing = Set(objects.compactMap(\.key.database)).subtracting(covered)
        guard !missing.isEmpty else { return [] }
        self = with(objects.filter { $0.key.database.map(missing.contains) != true })
        return missing.sorted()
    }
}

extension SchemaSnapshot.Object {
    /// The rules in the history have neither the names that a server chose nor
    /// the type of a generated column that its definition leaves out.
    fileprivate func asInHistory(hasTypes: Bool) -> Self {
        let known = rules.map { all -> TableRules in
            var rules = all
            rules.systemNames = nil
            for place in rules.columns.indices { rules.columns[place].declared = nil }
            return rules
        }
        var object = Self(key: key, definition: hasTypes ? definition : listed ?? definition, rules: known, unread: unread)
        object.unrecorded = unrecorded
        if hasTypes { object.listed = listed }
        return object
    }

    /// Both without the facts that one of them does not have. An object on one
    /// side only stays as it is.
    ///
    /// - Parameter followsPath: whether the types and defaults leave out the
    ///   schemas in the search path of an account, which need not be the one
    ///   of the other side.
    static func alike(_ first: Self?, _ second: Self?, followsPath: Bool) -> (Self?, Self?) {
        guard let one = first, var other = second else { return (first, second) }
        if followsPath { other = other.named(like: one) }
        let missing = one.unrecorded.union(other.unrecorded)
        guard !missing.isEmpty else { return (one, other) }
        // Without a name on one side, one on the other says nothing.
        let isUnnamed = [one, other].contains { object in
            object.unrecorded.contains("key_rules") && (object.rules?.foreignKeys ?? []).contains { $0.name == nil }
        }
        return (one.without(missing, keyNames: !isUnnamed), other.without(missing, keyNames: !isUnnamed))
    }

    /// Of PostgreSQL, which alone leaves out what the search path finds.
    private func named(like one: Self) -> Self {
        guard let own = definition, let model = one.definition, own != model else { return self }
        let columns = Dictionary(model.columns.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let named = own.columns.map { column -> SchemaDefinition.Column in
            guard let match = columns[column.name] else { return column }
            var value = column.defaultValue
            if let written = value, let known = match.defaultValue, SearchPath.isSame(written, known, on: .postgres) { value = known }
            return SchemaDefinition.Column(
                name: column.name, type: SearchPath.isSame(column.type, match.type, on: .postgres) ? match.type : column.type,
                nullable: column.nullable, defaultValue: value, primaryKey: column.primaryKey
            )
        }
        var object = Self(key: key, definition: SchemaDefinition(columns: named, indexes: own.indexes), rules: rules, unread: unread)
        object.unrecorded = unrecorded
        return object
    }

    private func without(_ missing: Set<String>, keyNames: Bool) -> Self {
        let known = missing.contains("type_length") ? listed ?? definition : definition
        var object = Self(
            key: key, definition: known.map { Self.definition($0, without: missing) },
            rules: rules.map { Self.rules($0, of: key, without: missing, keyNames: keyNames) }, unread: unread
        )
        object.unrecorded = unrecorded
        return object
    }

    private static func definition(_ definition: SchemaDefinition, without missing: Set<String>) -> SchemaDefinition {
        var columns = definition.columns
        if missing.contains("default") {
            columns = columns.map { column in
                SchemaDefinition.Column(
                    name: column.name, type: column.type, nullable: column.nullable, defaultValue: nil, primaryKey: column.primaryKey
                )
            }
        }
        if missing.contains("column_order") { columns.sort { $0.name < $1.name } }
        return SchemaDefinition(columns: columns, indexes: definition.indexes)
    }

    /// The indexes of the definition are compared where those of the rules are
    /// missing, and the primary key where the constraints are.
    private static func rules(
        _ all: TableRules, of key: SchemaObjectKey, without missing: Set<String>, keyNames: Bool
    ) -> TableRules {
        var rules = all
        if missing.contains("constraints") { rules.constraints = [] }
        if missing.contains("indexes") { rules.indexes = [] }
        if missing.contains("columns") { (rules.columns, rules.collation) = ([], nil) }
        if missing.contains("options") { rules.options = nil }
        if missing.contains("view_text") { rules.viewText = nil }
        if missing.contains("foreign_keys") { rules.foreignKeys = [] }
        if missing.contains("key_rules") {
            for place in rules.foreignKeys.indices {
                rules.foreignKeys[place].onDelete = nil
                rules.foreignKeys[place].onUpdate = nil
                rules.foreignKeys[place].isEnforced = nil
                rules.foreignKeys[place].isValidated = nil
                if !keyNames { rules.foreignKeys[place].name = nil }
                if rules.foreignKeys[place].referencedSchema == key.database { rules.foreignKeys[place].referencedSchema = nil }
            }
        }
        let hidden = missing.intersection(["constraints", "columns", "options"])
        if !hidden.isEmpty { rules.unknown = Set(rules.unknown ?? []).union(hidden).sorted() }
        return rules
    }
}

/// PostgreSQL leaves out the schema of a type, a function or a sequence that
/// the search path of the account finds: `status` for `app.status`.
enum SearchPath {
    /// Whether two texts differ in nothing but schemas that one of them leaves
    /// out. Two schemas that are both written are a difference.
    static func isSame(_ one: String, _ other: String, on engine: SchemaSnapshot.Engine) -> Bool {
        guard one != other else { return true }
        let (first, second) = (engine.tokens(in: one), engine.tokens(in: other))
        var (left, right) = (0, 0)
        while left < first.count, right < second.count {
            if first[left].text == second[right].text || isSameObject(first, left, second, right) {
                left += 1
                right += 1
            } else if name(behindSchemaAt: left, in: first) == second[right].text {
                left += 2
            } else if name(behindSchemaAt: right, in: second) == first[left].text {
                right += 2
            } else {
                return false
            }
        }
        return left == first.count && right == second.count
    }

    /// `type` as it reads where the search path finds each of its names, so
    /// that one type gives one text whoever reads it.
    static func withoutSchemas(_ type: String) -> String {
        let tokens = CatalogToken.all(in: type)
        var text = "", copied = type.startIndex
        for place in tokens.indices where name(behindSchemaAt: place, in: tokens) != nil {
            text += type[copied..<tokens[place].source.startIndex]
            copied = tokens[place + 2].source.startIndex
        }
        return text + type[copied...]
    }

    private static func name(behindSchemaAt place: Int, in tokens: [CatalogToken]) -> String? {
        guard place + 2 < tokens.count, tokens[place + 1].text == "." else { return nil }
        let isName = tokens[place].kind == .quotedName || (tokens[place].kind == .word && tokens[place].text.first?.isNumber == false)
        return isName ? tokens[place + 2].text : nil
    }

    /// `nextval('app.orders_id_seq'::regclass)` beside `'orders_id_seq'`.
    private static func isSameObject(_ first: [CatalogToken], _ left: Int, _ second: [CatalogToken], _ right: Int) -> Bool {
        guard isObjectName(first, left), isObjectName(second, right) else { return false }
        let (one, other) = (first[left].text.dropFirst(), second[right].text.dropFirst())
        return one.hasSuffix(".\(other)") || other.hasSuffix(".\(one)")
    }

    private static func isObjectName(_ tokens: [CatalogToken], _ place: Int) -> Bool {
        guard tokens[place].kind == .string, place + 3 < tokens.count, tokens[place + 1].text == ":", tokens[place + 2].text == ":" else {
            return false
        }
        return ["regclass", "regproc", "regprocedure", "regtype", "regconfig"].contains(tokens[place + 3].text)
    }
}
