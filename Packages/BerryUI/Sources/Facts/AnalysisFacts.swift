import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

extension TabFacts {
    // MARK: Insights

    /// The words of a finding are the app's own and name tables, columns and
    /// indexes, and no value.
    init(_ insights: ToolScreens.Insights?, _ reader: TabReader) {
        var lines = ["The insights: what the app finds in the stored schema and in recent queries, without asking the database."]
        guard let insights, !(insights.isLoading && insights.list.isEmpty) else {
            self.init(lines + ["Nothing is loaded yet."])
            return
        }
        if insights.list.isEmpty { lines.append("Nothing was found.") }
        let counts = [Insight.Severity.critical, .warning, .info].map { severity in
            (severity.label, insights.list.count { $0.severity == severity })
        }
        lines.append("Findings: " + counts.map { "\($0.1) \($0.0)" }.joined(separator: ", ") + ".")
        if let reason = insights.workloadSkipped { lines.append("Recent queries were not looked at: \(Self.words(reason)).") }
        let selected = insights.selected
        if let selected { lines.append("Selected: \(selected.title).") }
        let others = insights.list.filter { $0.place != selected?.place }
        // Those about the same table come next.
        let table = selected?.target
        var ordered: [Insight] = selected.map { [$0] } ?? []
        ordered += others.filter { table != nil && $0.target == table }
        ordered += others.filter { table == nil || $0.target != table }
        self.init(lines, ordered.map { insight in
            Entry(.finding, [insight.targetName, insight.title].compactMap(\.self).joined(separator: " ")) {
                var text = "Finding (\(insight.severity.label), \(insight.category.rawValue)): \(insight.title). \(insight.reason)"
                if let table = insight.target { text += "\n  about the table \(Self.name(table.database, table.name))" }
                if let example = insight.exampleSQL { text += "\n  one of those statements: \(reader.own(example, limit: 1_000))" }
                if let fix = insight.suggestedSQL { text += "\n  suggested statement, not run: \(reader.own(fix))" }
                return text
            }
        })
    }

    private static func words(_ reason: ProbeSkipReason) -> String {
        switch reason {
        case .noProfile: "the connection is not a saved one"
        case .production: "the connection is marked as production"
        case .planUnsupported: "the server gives no plans"
        case .engineDeferred: "the app does not read the plans of this server yet"
        case .sessionHoldsHiddenState: "a transaction or a setting is open on the connection"
        case .sideConnectionUnavailable: "no separate connection is there for plans"
        }
    }

    // MARK: Graph Explorer

    init(_ graph: ToolScreens.GraphExplorer?, _ reader: TabReader) {
        let title = "The graph explorer: what depends on a table, by the foreign keys and views of the stored schema."
        guard let graph, let tables = graph.tables else {
            self.init([title, "Nothing is loaded yet."])
            return
        }
        var lines = [title, "It lists \(Kind.table.count(tables.count))."]
        if let selected = graph.selected { lines.append("Selected: the table \(Self.name(selected)).") } else { lines.append("No table is selected.") }
        var entries: [Entry] = []
        if let overview = graph.shown {
            entries.append(Entry(.table, Self.name(overview.table)) {
                func list(_ tables: [SchemaObjectKey]) -> String {
                    tables.isEmpty ? "none" : "\(tables.count): " + tables.map { Self.name($0) }.joined(separator: ", ")
                }
                return """
                    Table \(Self.name(overview.table))
                      refers to \(list(overview.dependsOn))
                      referred to by \(list(overview.dependents))
                      affected by a change of it, directly or through others \(list(overview.blastRadius))
                    """
            })
            if let impact = graph.impact {
                lines.append("Of the recent queries on this connection, \(impact.affectedQueries.count) different ones use it or a table affected by it, run \(impact.totalCallCount) times.")
                entries += impact.affectedQueries.map { query in
                    Entry(.query, nil) { "Run \(query.frequency) times: \(reader.own(query.sql, limit: 2_000))" }
                }
            }
        } else if graph.selected != nil {
            lines.append("What depends on it is still being read.")
        }
        entries += tables.filter { $0 != graph.shown?.table }.map { table in Entry(.table, Self.name(table)) { "Table \(Self.name(table))" } }
        self.init(lines, entries)
    }

    // MARK: Schema history

    init(_ history: ToolScreens.SchemaHistory?, _ reader: TabReader) {
        var lines = ["The schema history: the changes the app recorded each time it read the schema."]
        guard let history else {
            self.init(lines + ["Nothing is loaded yet."])
            return
        }
        switch history.marks {
        case .loading:
            self.init(lines + ["Nothing is loaded yet: the changes are being read."])
            return
        case .failed(let reason):
            self.init(lines + ["The changes could not be read: \(reader.error(reason))"])
            return
        case .loaded(let all):
            if all.isEmpty { lines.append("No change is recorded yet.") }
            if let oldest = all.last { lines.append("It begins \(Self.time(oldest.at)).") }
        }
        if let object = history.object { lines.append("Only the changes of \(Self.name(object)) are shown.") }

        var entries: [Entry] = []
        if let detail = history.detail, let mark = history.shown.first(where: { $0.id == detail.markID }) {
            lines.append("Selected: the change of \(Self.time(mark.at)), \(Self.counts(of: mark)).")
            if detail.isFirstRecord { lines.append("It is the first record: what was there when the app looked for the first time, not a change.") }
            if detail.isLoading { lines.append("What it did is still being read.") }
            if let failure = detail.failure { lines.append("What it did could not be read: \(reader.error(failure))") }
            entries = detail.groups.groups.map { group in Entry(.object, Self.name(group.id)) { Self.text(of: group, reader) } }
        }
        entries += history.shown.filter { $0.id != history.detail?.markID }.map { mark in
            Entry(.change, Self.time(mark.at)) { "Another change, of \(Self.time(mark.at)): \(Self.counts(of: mark))" }
        }
        self.init(lines, entries)
    }

    private static func name(_ key: SchemaObjectKey) -> String { name(key.database, key.name) }

    private static func counts(of mark: SchemaChangeRecord) -> String {
        let counts = [
            (mark.added, "added"), (mark.changed, "changed"), (mark.removed, "removed"), (mark.relationsAdded, "foreign keys added"),
            (mark.relationsRemoved, "foreign keys removed"),
        ]
        let words = counts.filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        return words.isEmpty ? "nothing counted" : words.joined(separator: ", ")
    }

    private static func text(of group: SchemaChangeGroup, _ reader: TabReader) -> String {
        let change = group.change.map { ", \($0)" } ?? ""
        var lines = ["\(name(group.id))\(change)"]
        for row in group.rows {
            let attributes = row.attributes.map { text(of: $0, reader) }.joined(separator: "; ")
            lines.append("  \(row.kind) \(text(of: row.subject))" + (attributes.isEmpty ? "" : ": \(attributes)"))
        }
        return lines.joined(separator: "\n")
    }

    private static func text(of subject: SchemaChangeRow.Subject) -> String {
        switch subject {
        case .column(let column): "column \(name(column))"
        case .index(let index): "index \(name(index))"
        case .foreignKey(let key): "foreign key \(name(key))"
        case .columnOrder: "order of the columns"
        case .earlierDefinitionGone: "definition, whose earlier version is not kept"
        case .unspecified: "definition, in a way the app does not record"
        }
    }

    private static func text(of attribute: SchemaChangeRow.Attribute, _ reader: TabReader) -> String {
        func text(_ value: SchemaChangeRow.Attribute.Value) -> String {
            switch value {
            // A default can hold a value of the data.
            case .text(let text): attribute.name == .defaultValue ? reader.own(text) : attribute.name == .type ? typeName(text) : name(text)
            case .flag(let isOn): isOn ? "yes" : "no"
            case .none: "none"
            }
        }
        let title = switch attribute.name {
        case .type: "type"
        case .nullable: "nullable"
        case .defaultValue: "default"
        case .primaryKey: "primary key"
        case .columns: "columns"
        case .unique: "unique"
        }
        return "\(title) from \(text(attribute.before)) to \(text(attribute.after))"
    }
}

extension TabFacts.Kind {
    static let query = Self("query", "queries")
    static let object = Self("object")
    static let change = Self("recorded change")
}
