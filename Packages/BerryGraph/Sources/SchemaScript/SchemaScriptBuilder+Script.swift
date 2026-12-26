import BerryCore
import BerryDriverKit
import BerryStore

extension SchemaScriptBuilder {
    /// The script for `chosen`. Nil when nothing is chosen.
    ///
    /// What the engine refuses is taken out with its reason and the rest is
    /// planned again, so that every chosen difference has a statement or a
    /// reason in the end.
    /// - Parameter read: the tables of `tables(for:)` as they are now, by
    ///   their keys.
    /// - Parameter isGentle: whether the statements let others go on using
    ///   the tables, where the engine has a form for it.
    public func script(for chosen: Set<Item.ID>, read: [SchemaObjectKey: TableDesign], isGentle: Bool = false) -> SchemaScript? {
        guard !chosen.isEmpty else { return nil }
        var left: [Item.ID: SchemaScriptObstacle] = [:]
        for item in items where chosen.contains(item.id) { left[item.id] = item.obstacle }
        var wanted = Set(items.map(\.id)).intersection(chosen).subtracting(left.keys)
        while true {
            takeOutDependents(&wanted, &left)
            guard !wanted.isEmpty else { return empty(left) }
            let trial = attempt(wanted, read: read, isGentle: isGentle)
            let refused = trial.refused.filter { wanted.contains($0.key) }
            if refused.isEmpty, let script = trial.script { return script.leaving(left) }
            guard !refused.isEmpty else {
                for item in wanted { left[item] = .noStatement }
                return empty(left)
            }
            left.merge(refused) { first, _ in first }
            wanted.subtract(refused.keys)
        }
    }

    private func empty(_ left: [Item.ID: SchemaScriptObstacle]) -> SchemaScript {
        SchemaScript(
            engine: engine, statements: [], wayBack: [], left: left, isWayBackPartial: false, columnsAtEnd: [], hasGentlerForm: false
        )
    }

    /// Those that need one that is not in the script.
    private func takeOutDependents(_ wanted: inout Set<Item.ID>, _ left: inout [Item.ID: SchemaScriptObstacle]) {
        var isChanging = true
        while isChanging {
            isChanging = false
            for item in items where wanted.contains(item.id) {
                let missing = item.needs.subtracting(wanted)
                guard let first = missing.min(by: { places[$0] ?? 0 < places[$1] ?? 0 }) else { continue }
                wanted.remove(item.id)
                left[item.id] = .needs(first)
                isChanging = true
            }
        }
    }

    private struct Attempt {
        var script: SchemaScript?
        var refused: [Item.ID: SchemaScriptObstacle] = [:]
    }

    private func attempt(_ wanted: Set<Item.ID>, read: [SchemaObjectKey: TableDesign], isGentle: Bool) -> Attempt {
        let designs = SchemaScriptDesigns(self, wanted, read: read)
        var refused: [Item.ID: SchemaScriptObstacle] = [:]
        for item in designs.missing { refused[item] = .tableNotRead }
        for (table, edits) in DesignEditDiff.blocked(original: designs.original, edited: designs.edited, driver: driver) {
            for edit in edits {
                for item in designs.items(of: edit, in: table) where refused[item] == nil { refused[item] = .blocked(edit) }
            }
        }
        guard refused.isEmpty else { return Attempt(refused: refused) }

        var alteration = TableAlteration(original: designs.original, edited: designs.edited, driver: driver)
        let plan = alteration.plan
        let views = SchemaScriptViews(self, wanted, plan, designs)
        guard views.refused.isEmpty else { return Attempt(refused: views.refused) }
        let planned: [PlannedStatement]
        let hasGentlerForm: Bool
        do {
            let usual = try alteration.plannedStatements(dialect: dialect)
            let suits = OnlineSchemaChange(driver)?.suits(usual, dialect: dialect) ?? false
            hasGentlerForm = suits && !changesPartitioned(wanted)
            alteration.isOnline = isGentle && hasGentlerForm
            planned = alteration.isOnline ? try alteration.plannedStatements(dialect: dialect) : usual
        } catch {
            let change = (error as? SchemaChangeNotExpressible)?.change
            let named = change.map { designs.items(of: $0) } ?? []
            for item in named.isEmpty ? wanted : named { refused[item] = .noStatement }
            return Attempt(refused: refused)
        }
        var steps = views.forward().first
        steps += planned.map { SchemaScriptStep($0, Self.items(of: $0, designs), missingTypes(for: $0) + notes(on: $0)) }
        steps += designs.adjustments.compactMap(\.forward)
        steps += views.forward().last
        let covered = steps.reduce(into: Set<Item.ID>()) { $0.formUnion($1.items) }
        for item in wanted.subtracting(covered) { refused[item] = .noStatement }
        guard refused.isEmpty else { return Attempt(refused: refused) }

        let back = wayBack(plan, designs, views)
        let isPartial = back.isPartial || items.contains { wanted.contains($0.id) && $0.unrestored != nil }
        return Attempt(script: SchemaScript(
            engine: engine, statements: numbered(steps), wayBack: numbered(back.steps), left: [:], isWayBackPartial: isPartial,
            columnsAtEnd: designs.columnsAtEnd, hasGentlerForm: hasGentlerForm
        ))
    }

    /// PostgreSQL builds and removes no index of a partitioned table
    /// CONCURRENTLY
    /// (https://www.postgresql.org/docs/current/sql-createindex.html#SQL-CREATEINDEX-CONCURRENTLY,
    /// https://www.postgresql.org/docs/current/sql-dropindex.html).
    private func changesPartitioned(_ wanted: Set<Item.ID>) -> Bool {
        guard engine == .postgres else { return false }
        let changed = Set(wanted.map(\.object))
        return comparison.entries.contains { entry in
            changed.contains(entry.id) && entry.target?.rules?.options?.contains(where: SchemaScriptItems.isPartitioning) == true
        }
    }

    private static func items(of statement: PlannedStatement, _ designs: SchemaScriptDesigns) -> Set<Item.ID> {
        guard statement.online?.isSetting != true else { return [] }
        return statement.changes.reduce(into: []) { $0.formUnion(designs.items(of: $1)) }
    }

    // MARK: - What is said beside a statement

    private func notes(on statement: PlannedStatement) -> [SchemaScript.Statement.Note] {
        statement.changes.compactMap { change -> SchemaScript.Statement.Note? in
            switch change {
            case .alterColumn(_, let old, let new) where engine == .postgres && old.type != new.type:
                // https://www.postgresql.org/docs/current/sql-altertable.html
                let isText = ColumnTypeRules.isCharacterType(new.type) || new.type.contains("citext")
                return ColumnTypeRules.isCharacterType(old.type) && !isText ? .needsCast(new.type) : nil
            case .addColumn(_, let column) where engine.hasColumnComments && !column.isNullable && column.defaultValue == nil:
                let words = CatalogToken.all(in: column.type, readsBackslashes: true)
                return words.contains { $0.isWord("AUTO_INCREMENT") || $0.isWord("GENERATED") } ? nil : .implicitValue(column.name)
            default: return nil
            }
        }
    }

    /// PostgreSQL names the schema of every type that is not its own, since
    /// the catalog is read with an empty search path (`format_type_extended`
    /// in https://github.com/postgres/postgres/blob/master/src/backend/utils/adt/format_type.c).
    private func missingTypes(for statement: PlannedStatement) -> [SchemaScript.Statement.Note] {
        guard engine == .postgres else { return [] }
        let types = statement.changes.flatMap { change -> [String] in
            switch change {
            case .createTable(_, let table): table.columns.map(\.type)
            case .addColumn(_, let column), .alterColumn(_, _, let column): [column.type]
            default: []
            }
        }
        let known = Set(comparison.entries.flatMap { $0.target?.definition?.columns ?? [] }.compactMap { Self.ownType($0.type) })
        return Set(types.compactMap(Self.ownType)).subtracting(known).sorted().map { .needsType($0) }
    }

    /// `staging.order_status` of `staging.order_status[]`
    private static func ownType(_ type: String) -> String? {
        let words = Array(CatalogToken.all(in: type).prefix(3))
        guard words.count == 3, words[1].text == "." else { return nil }
        return "\(words[0].name).\(words[2].name)"
    }

    private func numbered(_ steps: [SchemaScriptStep]) -> [SchemaScript.Statement] {
        let isMarked = steps.count > 1 && dialect.transactions.ddl != .transactional
        return steps.enumerated().map { place, step in
            var planned = step.planned
            if isMarked { planned.risks.insert(.nonTransactional) }
            let own = step.items.sorted { places[$0] ?? 0 < places[$1] ?? 0 }
            return SchemaScript.Statement(id: place, planned: planned, items: own, notes: step.notes)
        }
    }

    // MARK: - The way back

    private func wayBack(
        _ plan: SchemaChangePlan, _ designs: SchemaScriptDesigns, _ views: SchemaScriptViews
    ) -> (steps: [SchemaScriptStep], isPartial: Bool) {
        let inverses = plan.changes.reversed().compactMap { restorable($0.inverse) }
        let copies = inverses.filter { if case .rebuildTable = $0 { true } else { false } }
        let others = inverses.filter { if case .rebuildTable = $0 { false } else { true } }
        var isPartial = inverses.count < plan.changes.count
        var steps = views.back().first + designs.adjustments.reversed().compactMap(\.back)
        // SQLite writes the copies of a plan first. They have to come last
        // here, by the names the tables had.
        for changes in [others + designs.indexesOfDroppedTables + designs.droppedWithColumns, copies] {
            var left = changes
            while !left.isEmpty {
                do {
                    let converted = Self.retyped(left)
                    let statements = try driver.schemaChangeEmitter?.statements(
                        for: SchemaChangePlan(changes: left, convertedColumns: converted), dialect: dialect
                    ) ?? []
                    steps += statements.map { statement in
                        let lost = statement.changes.compactMap { Self.loss($0, plan) }.prefix(1)
                        return SchemaScriptStep(statement, Self.items(of: statement, designs), Array(lost) + notes(on: statement))
                    }
                    break
                } catch {
                    isPartial = true
                    guard let change = (error as? SchemaChangeNotExpressible)?.change, let place = left.firstIndex(of: change) else { break }
                    left.remove(at: place)
                }
            }
        }
        steps += designs.adjustments.compactMap(\.restoring)
        steps += views.back().last
        return (steps, isPartial)
    }

    /// A column of the primary key gets that again from the change of the
    /// key. Nil for a column that SQLite does not add to a table that is
    /// there: a required one without a default, one with a default that is
    /// worked out and one whose generated values are stored
    /// (https://www.sqlite.org/lang_altertable.html#altertabaddcol).
    private func restorable(_ change: SchemaChange) -> SchemaChange? {
        guard case .addColumn(let table, var column) = change else { return change }
        if engine == .sqlite {
            let isAddable = column.defaultValue.map(SchemaScriptSpelling.isConstant) ?? column.isNullable
            guard isAddable, !column.type.hasSuffix(" STORED") else { return nil }
        }
        guard column.isPrimaryKey else { return change }
        column.isPrimaryKey = false
        column.isNullable = false
        return .addColumn(table, column)
    }

    private static func retyped(_ changes: [SchemaChange]) -> Set<String> {
        Set(changes.compactMap { change -> String? in
            if case .alterColumn(_, let old, let new) = change, old.type != new.type { new.name } else { nil }
        })
    }

    /// What is still gone after `change`, which leads back from one that lost
    /// or converted values.
    private static func loss(_ change: SchemaChange, _ plan: SchemaChangePlan) -> SchemaScript.Statement.Note? {
        switch change {
        case .createTable: return .tableWithoutData
        case .addColumn: return .withoutData
        case .alterColumn(_, let now, _): return plan.convertedColumns.contains(now.name) ? .withoutData : nil
        case .rebuildTable(_, let rebuild):
            let isConverted = rebuild.changes.contains { change in
                if case .alterColumn(_, let old, let new) = change { old.type != new.type } else { false }
            }
            return isConverted ? .withoutData : nil
        default: return nil
        }
    }
}

extension SchemaScriptBuilder {
    /// The functions in the defaults that `script` writes whose schema the
    /// source does not tell.
    ///
    /// The history of PostgreSQL has a default as `pg_get_expr` gave it under
    /// the search path of the account: `new_id()` for `app.new_id()`
    /// (https://www.postgresql.org/docs/current/functions-info.html). Where the
    /// script runs, that finds nothing or a function of another schema. Only
    /// the usual ones of the server itself are left out.
    public func functionsWithoutSchema(in script: SchemaScript) -> [String] {
        guard engine == .postgres, comparison.sourceOrigin == .history else { return [] }
        let written = Set(script.statements.flatMap(\.items))
        var names: Set<String> = []
        for entry in comparison.entries {
            let isNew = entry.target == nil && written.contains(Item.ID(object: entry.id, part: .object, action: .create))
            let changed = (entry.definition?.columnsChanged ?? []).filter { $0.from.defaultValue != $0.to.defaultValue }.map(\.name)
            for column in entry.source?.definition?.columns ?? [] {
                let part = Item.Part.column(column.name)
                let isAdded = written.contains(Item.ID(object: entry.id, part: part, action: .create))
                let isChanged = changed.contains(column.name) && written.contains(Item.ID(object: entry.id, part: part, action: .change))
                if isNew || isAdded || isChanged { names.formUnion(Self.unqualifiedCalls(in: column.defaultValue ?? "")) }
            }
        }
        return names.sorted()
    }

    private static func unqualifiedCalls(in expression: String) -> [String] {
        let known: Set<String> = [
            "now", "nextval", "gen_random_uuid", "uuidv4", "uuidv7", "random", "md5", "timezone", "date_trunc", "to_char", "lower", "upper",
            "clock_timestamp", "statement_timestamp", "transaction_timestamp", "jsonb_build_object", "json_build_object",
        ]
        let tokens = CatalogToken.all(in: expression)
        return tokens.indices.dropLast().compactMap { place -> String? in
            let token = tokens[place]
            // The server puts a name with capitals in quotes and writes its own
            // words, such as COALESCE, in capitals.
            let isName = token.kind == .quotedName || (token.kind == .word && token.text == token.text.lowercased())
            guard isName, tokens[place + 1].text == "(" else { return nil }
            // A name behind a dot has its schema, and one behind `::` is a type,
            // as is `varying` of `character varying(20)`.
            let before = place > 0 ? tokens[place - 1].text : ""
            return [".", ":", "character", "bit"].contains(before) || known.contains(token.name) ? nil : token.name
        }
    }
}

extension SchemaScript {
    fileprivate func leaving(_ left: [SchemaScriptItem.ID: SchemaScriptObstacle]) -> SchemaScript {
        SchemaScript(
            engine: engine, statements: statements, wayBack: wayBack, left: left, isWayBackPartial: isWayBackPartial,
            columnsAtEnd: columnsAtEnd, hasGentlerForm: hasGentlerForm
        )
    }
}
