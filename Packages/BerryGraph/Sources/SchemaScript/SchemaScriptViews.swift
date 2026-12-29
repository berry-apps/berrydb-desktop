import BerryCore
import BerryDriverKit
import BerryStore

/// The views that a script removes, makes or makes again.
///
/// PostgreSQL keeps a column that a view uses from getting another type, and a
/// view from being dropped while another one uses it
/// (https://www.postgresql.org/docs/current/ddl-depend.html). SQLite reads
/// every view when a column or a table gets another name and refuses when one
/// does not fit (https://www.sqlite.org/lang_altertable.html#altertabrename).
/// Both take a view away first. MySQL, MariaDB and SQL Server put another
/// query in its place, which keeps the rights to it, though on the first two
/// not its definer. A view WITH SCHEMABINDING on SQL Server holds on to what
/// it uses and is taken away too
/// (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-view-transact-sql).
struct SchemaScriptViews {
    typealias Item = SchemaScriptItem

    /// A view with the text of one side.
    struct View {
        let object: SchemaSnapshot.Object
        let name: TableRef
        let spelling: SchemaScriptSpelling
    }

    private struct Change {
        /// The entry of the view.
        let id: SchemaObjectKey
        /// Nil where there is none.
        let before: View?
        let after: View?
        var items: Set<Item.ID>
        /// Whether it is taken away first and not replaced where it is.
        var isRemoved: Bool
    }

    private let builder: SchemaScriptBuilder
    private var changes: [Change] = []
    /// Those that set a comment, behind the statements that make views.
    private var comments: (forward: [SchemaScriptStep], back: [SchemaScriptStep]) = ([], [])
    /// Items that a view stands in the way of.
    private(set) var refused: [Item.ID: SchemaScriptObstacle] = [:]

    private var engine: SchemaSnapshot.Engine { builder.engine }
    private var lookup: SchemaScriptLookup { builder.lookup }

    init(_ builder: SchemaScriptBuilder, _ chosen: Set<Item.ID>, _ plan: SchemaChangePlan, _ designs: SchemaScriptDesigns) {
        self.builder = builder
        var reasons: [SchemaObjectKey: Set<Item.ID>] = [:]
        var renamed: Set<SchemaObjectKey> = []
        let byObject = Dictionary(grouping: chosen, by: \.object).mapValues { Set($0) }
        for entry in builder.comparison.entries where SchemaScriptLookup.isView(entry.id) {
            guard let object = entry.target else { continue }
            // Another comment is no reason to make a view again.
            let own = (byObject[entry.id] ?? []).filter { $0.part == .object }
            if !own.isEmpty { reasons[object.key] = own }
            for change in plan.changes where uses(object, change) {
                reasons[object.key, default: []].formUnion(designs.items(of: change))
                if Self.isRename(change) { renamed.insert(object.key) }
            }
        }
        let isAlwaysRemoved = engine == .postgres || engine == .sqlite
        // Those that would stand in the way of removing another one.
        let direct = reasons
        for (key, items) in direct {
            for view in lookup.views(using: [key]) where isAlwaysRemoved || isBound(view) {
                reasons[view.key, default: []].formUnion(items)
            }
        }
        for entry in builder.comparison.entries where SchemaScriptLookup.isView(entry.id) {
            if let object = entry.target {
                guard let items = reasons[object.key] else { continue }
                let isRemoved = isAlwaysRemoved || isBound(object)
                add(entry, object, items, chosen, isRenamed: renamed.contains(object.key), isRemoved: isRemoved)
            } else if let object = entry.source {
                let items = byObject[entry.id] ?? []
                if !items.isEmpty {
                    changes.append(Change(id: entry.id, before: nil, after: view(ofSource: entry, object), items: items, isRemoved: false))
                }
            }
        }
        for entry in builder.comparison.entries where SchemaScriptLookup.isView(entry.id) {
            setComment(of: entry, chosen.first { $0.object == entry.id && $0.part == .comment })
        }
    }

    /// A comment goes with a view that is taken away, and stays with one that
    /// is replaced where it is.
    ///
    /// - Parameter own: the item for another comment, where it is chosen.
    private mutating func setComment(of entry: SchemaComparison.Entry, _ own: Item.ID?) {
        let place = changes.firstIndex { $0.id == entry.id }
        guard own != nil || place != nil, let object = entry.target ?? entry.source else { return }
        let isRemoved = place.map { changes[$0].isRemoved } ?? false
        if let own, let place, isRemoved { changes[place].items.insert(own) }
        let change = place.map { changes[$0] }
        guard let view = entry.target.map({ name($0.key) }) ?? change?.after?.name else { return }
        let items = (change?.items ?? []).union(own.map { [$0] } ?? [])
        func setting(from old: String?, to new: String?, isAsRead: Bool = false) -> SchemaScriptStep? {
            builder.commentStep(CommentEdit(object: view, kind: object.commentKind, old: old, new: new), isAsRead: isAsRead, items)
        }
        let isKnown = object.commentObstacle(on: builder.driver) == nil
        guard let target = entry.target else {
            if isKnown, let step = setting(from: nil, to: object.comment) { comments.forward.append(step) }
            return
        }
        let wanted = own == nil ? target.comment : entry.source?.comment
        let isGone = change != nil && change?.after == nil
        if !isGone, let step = setting(from: isRemoved ? nil : target.comment, to: wanted, isAsRead: !isRemoved) { comments.forward.append(step) }
        if isKnown, let step = setting(from: isRemoved ? nil : wanted, to: target.comment) { comments.back.append(step) }
    }

    private mutating func add(
        _ entry: SchemaComparison.Entry, _ object: SchemaSnapshot.Object, _ items: Set<Item.ID>, _ chosen: Set<Item.ID>, isRenamed: Bool,
        isRemoved: Bool
    ) {
        if let reason = obstacle(of: object) {
            for item in items { refused[item] = reason }
            return
        }
        let before = View(object: object, name: name(object.key), spelling: builder.target)
        let own = chosen.first { $0.object == entry.id && $0.part == .object }
        if own?.action == .drop {
            changes.append(Change(id: entry.id, before: before, after: nil, items: items, isRemoved: true))
            return
        }
        // Made again, its text would be read in the mode of the target.
        if let reason = builder.meaning.obstacle(object.rules?.viewText) {
            for item in items { refused[item] = reason }
            return
        }
        // Made again, it would be without the comment it has.
        let hasNewComment = chosen.contains { $0.object == entry.id && $0.part == .comment }
        if isRemoved, !hasNewComment, let reason = object.commentObstacle(on: builder.driver) {
            for item in items { refused[item] = reason }
            return
        }
        var after = before
        let needs = builder.viewNeeds[entry.id] ?? []
        // Another comment says nothing about the query.
        let isSame = entry.outcome == .equal
            || (entry.outcome == .different && !entry.differsBesidesComment && entry.gaps.isEmpty && entry.unrecorded.isEmpty)
        if let source = entry.source, own != nil || (isSame && needs.isSubset(of: chosen)) {
            after = view(ofSource: entry, source)
        } else if isRenamed {
            // Its own query still has the old name.
            let missing = needs.subtracting(chosen).first
            for item in items { refused[item] = missing.map { .needs($0) } ?? .notRead(object.key.name) }
            return
        }
        changes.append(Change(id: entry.id, before: before, after: after, items: items, isRemoved: isRemoved))
    }

    private func view(ofSource entry: SchemaComparison.Entry, _ object: SchemaSnapshot.Object) -> View {
        let schema = builder.source.schema(object.key.database)
        var own = TableRef(database: schema, name: object.key.name)
        if let target = entry.target { own = name(target.key) }
        return View(object: object, name: own, spelling: builder.source)
    }

    private func name(_ key: SchemaObjectKey) -> TableRef {
        TableRef(database: engine == .sqlite ? nil : key.database, name: key.name)
    }

    /// Why a view of the target can be neither removed nor made again.
    private func obstacle(of object: SchemaSnapshot.Object) -> SchemaScriptObstacle? {
        if object.rules?.options?.contains("MATERIALIZED") == true { return .materializedView }
        guard let text = object.rules?.viewText else { return .notRead(object.key.name) }
        if TableRules.isKeptBack(text) { return .password }
        return engine == .sqlserver && object.definition?.indexes.isEmpty == false ? .indexedView : nil
    }

    // MARK: - What a change means for a view

    private static func isRename(_ change: SchemaChange) -> Bool {
        switch change {
        case .renameTable, .renameColumn: true
        case .alterColumn(_, let old, let new): old.name != new.name
        default: false
        }
    }

    private func uses(_ view: SchemaSnapshot.Object, _ change: SchemaChange) -> Bool {
        guard let words = lookup.targetWords[view.key] else { return false }
        func has(_ names: String?...) -> Bool { names.contains { $0.map { words.contains(lookup.folded($0)) } ?? false } }
        let table = change.table.name
        switch change {
        case .dropTable, .renameTable: return has(table)
        case .dropColumn(_, let column): return usesTable(words, table) && has(column.name)
        case .renameColumn(_, let from, _): return usesTable(words, table) && has(from)
        case .alterColumn(_, let old, let new):
            guard usesTable(words, table), has(old.name, new.name) else { return false }
            if old.name != new.name { return true }
            let isRetyped = old.type != new.type || old.definition?.collation != new.definition?.collation
            if isRetyped { return engine == .postgres || engine == .sqlserver }
            return old.isNullable != new.isNullable && isBound(view)
        case .addColumn:
            // `SELECT *` has the columns from when the view was made.
            let hasStar = view.rules?.viewText?.contains("*") == true
            return engine == .sqlserver && usesTable(words, table) && hasStar
        default: return false
        }
    }

    /// By either name, since the changes behind the renames have the new one.
    private func usesTable(_ words: Set<String>, _ name: String) -> Bool {
        if words.contains(lookup.folded(name)) { return true }
        return builder.comparison.entries.contains { entry in
            entry.source?.key.name == name && entry.targetName.map { words.contains(lookup.folded($0)) } == true
        }
    }

    private func isBound(_ view: SchemaSnapshot.Object) -> Bool {
        engine == .sqlserver && lookup.targetWords[view.key]?.contains(lookup.folded("SCHEMABINDING")) == true
    }

    // MARK: - Statements

    /// Those in front of the statements for tables, and those behind them.
    func forward() -> (first: [SchemaScriptStep], last: [SchemaScriptStep]) {
        let removed = changes.filter { $0.isRemoved && $0.before != nil }
        let made = changes.filter { $0.after != nil }
        return (removing(removed, \.before), making(made, \.after, \.before) + comments.forward)
    }

    func back() -> (first: [SchemaScriptStep], last: [SchemaScriptStep]) {
        // A new view goes, and one that was taken away on the way there is
        // taken away on the way back.
        let removed = changes.filter { $0.after != nil && ($0.before == nil || $0.isRemoved) }
        let made = changes.filter { $0.before != nil }
        return (removing(removed, \.after), making(made, \.before, \.after) + comments.back)
    }

    private func removing(_ changes: [Change], _ side: KeyPath<Change, View?>) -> [SchemaScriptStep] {
        sorted(changes, side).reversed().compactMap { change in
            guard let view = change[keyPath: side] else { return nil }
            return SchemaScriptStep("DROP VIEW \(builder.dialect.qualifiedName(of: view.name))", change.items)
        }
    }

    private func making(_ changes: [Change], _ side: KeyPath<Change, View?>, _ other: KeyPath<Change, View?>) -> [SchemaScriptStep] {
        sorted(changes, side).compactMap { change in
            guard let view = change[keyPath: side] else { return nil }
            var notes: [SchemaScript.Statement.Note] = []
            if change[keyPath: other] != nil {
                let isInvoker = view.object.rules?.options?.contains("SQL SECURITY INVOKER") == true
                if change.isRemoved {
                    notes = [.viewMadeAgain(view.name.name)]
                } else if engine.hasColumnComments, !isInvoker {
                    notes = [.definerChanges]
                }
            }
            return SchemaScriptStep(Self.statement(for: view, engine), change.items, notes: notes)
        }
    }

    /// Each behind the views it uses.
    private func sorted(_ changes: [Change], _ side: KeyPath<Change, View?>) -> [Change] {
        var names: [String: Set<String>] = [:]
        let all = changes.compactMap { change in change[keyPath: side].map { lookup.folded($0.name.name) } }
        for change in changes {
            guard let view = change[keyPath: side] else { continue }
            let own = lookup.folded(view.name.name)
            names[own, default: []].formUnion(lookup.words(view.object.rules?.viewText).intersection(all).subtracting([own]))
        }
        return DependencyOrder.sorted(changes, by: { change in change[keyPath: side].map { lookup.folded($0.name.name) } ?? "" }, needs: names)
    }

    static func statement(for view: View, _ engine: SchemaSnapshot.Engine) -> String {
        let dialect = view.spelling.dialect
        let name = dialect.qualifiedName(of: view.name)
        var text = view.spelling.text(view.object.rules?.viewText ?? "")
        while let last = text.last, last == ";" || last.isWhitespace { text.removeLast() }
        let options = view.object.rules?.options ?? []
        switch engine {
        case .postgres:
            let list = options.isEmpty ? "" : " WITH (\(options.joined(separator: ", ")))"
            return "CREATE VIEW \(name)\(list) AS\n\(text)"
        case .mysql, .mariadb:
            let security = options.contains("SQL SECURITY INVOKER") ? "SQL SECURITY INVOKER " : ""
            let check = options.first { $0.hasSuffix(" CHECK OPTION") }.map { "\n\($0)" } ?? ""
            return "CREATE OR REPLACE \(security)VIEW \(name) AS\n\(text)\(check)"
        case .sqlite: return text
        case .sqlserver:
            // CREATE VIEW has to be alone in its batch, and a script is one.
            let statement = ViewStatement(text)?.text(head: "CREATE OR ALTER VIEW \(name)") ?? text
            return "EXEC sys.sp_executesql \(SQLQuoting.unicode(statement))"
        }
    }
}
