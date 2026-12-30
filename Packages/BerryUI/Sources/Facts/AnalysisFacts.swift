import BerryAI
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

extension TabFacts {
    // MARK: Insights

    /// The words of a finding are the app's own. They name tables, columns and
    /// indexes, and have numbers and dates that the server keeps about them,
    /// such as the last number of a key. Of the answers only their number is
    /// given, without the text and without who wrote it.
    init(_ insights: ToolScreens.Insights?, _ reader: TabReader) {
        var lines = ["The insights: what the app finds in the schema, in the statistics of the server and in recent queries."]
        guard let insights, insights.coverage != nil || !insights.isLoading || !insights.isEmpty else {
            self.init(lines + ["Nothing is loaded yet."])
            return
        }
        if let coverage = insights.coverage {
            lines += Self.words(for: coverage)
            lines.append("Open findings: \(insights.findings.count). Answered by a person: \(insights.answered). Set aside by a person: \(insights.setAside).")
            // Which ones they are is what a person said, as a text is.
            if insights.confirmed > 0 { lines.append("Relationships that a person confirmed and no foreign key declares: \(insights.confirmed).") }
            lines.append("What people wrote about them is not given here.")
        } else {
            lines.append("The schema was not checked.")
        }
        if !insights.isLoading, !insights.isHistoryUnread {
            let counts = [Insight.Severity.critical, .warning, .info].map { severity in
                "\(insights.list.count { $0.severity == severity }) \(severity.label)"
            }
            lines.append("Findings about recent queries: " + counts.joined(separator: ", ") + ".")
        }
        if insights.isHistoryUnread { lines.append("Recent queries were not looked at: the stored history could not be read.") }
        if insights.queriesWithoutPlan > 0 {
            lines.append("Recent queries that were not looked at, as no plan of them was read: \(insights.queriesWithoutPlan).")
        }
        if let reason = insights.workloadSkipped { lines.append("Recent queries were not looked at: \(Self.words(reason)).") }
        if let selected = insights.selected { lines.append("Selected: \(Self.title(selected)).") }
        let ordered = insights.ordered
        self.init(lines, (ordered.near + ordered.others).map { item in
            Entry(.finding, Self.name(of: item)) {
                switch item {
                case .finding(let finding): Self.words(for: finding)
                case .query(let insight): Self.words(for: insight, reader)
                }
            }
        })
        near = ordered.near.isEmpty ? nil : ordered.near.count
    }

    /// For the tool that reads a tab, which the assistant can use whenever it
    /// wants to: what was found in a production database is only given with a
    /// question that a person asks on the screen.
    static let insightsOfProduction = TabFacts([
        "The insights of a production database.",
        "They are not given here. The user can ask about them with the Ask button on that screen.",
    ])

    /// What was looked at and what was not, in the words of the screen. A
    /// number of findings says nothing without it.
    private static func words(for coverage: FindingsReport.Coverage) -> [String] {
        let schemaRead = time(coverage.schemaReadAt)
        var lines = [
            coverage.isOneReading
                ? "The user had the database read once for this, at \(schemaRead). The result is not in the stored schema."
                : "The checks go by the stored schema, which was read at \(schemaRead).",
        ]
        if coverage.needsStatistics {
            lines.append(coverage.statisticsReadAt.map { "The statistics were read at \(time($0))." } ?? "No statistics were read.")
        }
        lines += FindingWords.coverage(coverage, in: .english)
        if let failure = coverage.statisticsFailure {
            let sentences = ["A later reading of the statistics failed at \(time(failure.at)).", FindingWords.why(failure, in: .english)]
            lines.append(sentences.filter { !$0.isEmpty }.joined(separator: " "))
        }
        if !coverage.unchecked.isEmpty {
            lines.append(FindingWords.unchecked(coverage, in: .english) + " These have to be told with the number of findings.")
            lines += coverage.unchecked.map { unchecked in
                "  \(FindingWords.name(unchecked.check, in: .english)): "
                    + unchecked.gaps.map { FindingWords.notChecked($0, in: .english) }.joined(separator: " ")
            }
        }
        if !coverage.notForEngine.isEmpty {
            lines.append(FindingWords.notForEngine(coverage.notForEngine.count, in: .english))
            lines += coverage.notForEngine.map { "  " + FindingWords.name($0, in: .english) }
        }
        return lines
    }

    /// Made for every entry, so without the sentence of the finding.
    private static func name(of item: ToolScreens.Insights.Item) -> String {
        switch item {
        case .finding(let finding): [finding.table.name, finding.place.column, finding.check.rawValue].compactMap(\.self).joined(separator: " ")
        case .query(let insight): [insight.targetName, insight.title].compactMap(\.self).joined(separator: " ")
        }
    }

    private static func title(_ item: ToolScreens.Insights.Item) -> String {
        switch item {
        case .finding(let finding): FindingWords.title(finding, in: .english)
        case .query(let insight): insight.title
        }
    }

    private static func words(for finding: Finding) -> String {
        """
        Finding: \(FindingWords.title(finding, in: .english)).
          about the table \(name(finding.table.database, finding.table.name))
          evidence: \(words(for: finding.evidence))
          what it means, and what to know before acting on it: \(FindingWords.explanation(finding, in: .english))
          question for the people who know the database: \(FindingWords.question(finding.check, in: .english))
        """
    }

    private static func words(for insight: Insight, _ reader: TabReader) -> String {
        var text = "Finding (\(insight.severity.label), \(insight.category.rawValue)): \(insight.title). \(insight.reason)"
        if let table = insight.target { text += "\n  about the table \(name(table.database, table.name))" }
        if let example = insight.exampleSQL { text += "\n  one of those statements: \(reader.own(example, limit: 1_000))" }
        return text
    }

    private static func words(for evidence: Evidence) -> String {
        let count = switch evidence.count {
        case .exact: "exact"
        case .estimate: "estimated"
        case .atLeast: "at least this much, since the count ended early"
        case .sample: "worked out from a sample"
        case .notCounted: evidence.reason.map { FindingWords.reason($0, in: .english) } ?? "not read"
        }
        let source: String? = evidence.source.map { source in
            switch source {
            case .statistics: "statistics that the server keeps"
            case .tableCount: "a count that the table keeps"
            case .emptyStorage: "the size of the stored data, which is none"
            case .query where evidence.count == .sample: "a query that read some of the rows"
            case .query: "a query that counted the rows"
            case .storedSize: "the space that the stored data takes"
            case .catalog: "the catalog of the server"
            case .counters(let since?): "counters that the server keeps since \(time(since))"
            case .counters(nil): "counters of the server, which does not say for certain since when it counts"
            case .names: "names and types alone, no values were compared"
            case .definitionText: "the text of a definition, which the app read and not the server"
            case .unknown: "a source that this version of the app does not know"
            }
        }
        return [count, source.map { "from \($0)" }, evidence.readAt.map { "read at \(time($0))" }].compactMap(\.self).joined(separator: ", ")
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

    /// The constraints and index options the explorer also shows are those that
    /// `graph_query` and `get_schema` give.
    init(_ graph: ToolScreens.GraphExplorer?, _ reader: TabReader) {
        let title = "The graph explorer: what depends on a table or view, by the foreign keys and views of the stored schema."
        guard let graph, let objects = graph.objects else {
            self.init([title, "Nothing is loaded yet."])
            return
        }
        let views = objects.count(where: \.isView)
        var lines = [title, "It lists \(Kind.table.count(objects.count - views)) and \(Kind.view.count(views))."]
        if let id = graph.selected, let selected = objects.first(where: { $0.id == id }) ?? graph.shown?.object {
            lines.append("Selected: the \(Self.words(for: selected)).")
        } else if graph.selected == nil {
            lines.append("Nothing is selected.")
        }
        var entries: [Entry] = []
        if let overview = graph.shown {
            entries.append(Self.entry(overview))
            lines.append("Its constraints and index options are on the screen too and are not given here.")
            if graph.listsRoutines {
                lines.append("Which functions, procedures and triggers use it is on the screen too and is not given here.")
            }
            if let impact = graph.impact {
                lines.append("Of the recent queries on this connection, \(impact.affectedQueries.count) different ones use it or a table affected by it, run \(impact.totalCallCount) times.")
                let statements = impact.affectedQueries.filter { !StoredRequest.isOne($0.sql) }
                let leftOut = impact.affectedQueries.count - statements.count
                if leftOut > 0 { lines.append(StoredRequest.note(leftOut)) }
                entries += statements.map { query in
                    Entry(.query, nil) { "Run \(query.frequency) times: \(reader.own(query.sql, limit: 2_000))" }
                }
            }
        } else if graph.selected != nil {
            lines.append("What depends on it is still being read.")
        }
        let own = entries.count, shownID = graph.shown?.object.id
        entries += objects.filter { $0.id != shownID }.map { object in
            Entry(object.isView ? .view : .table, Self.name(object.key)) { Self.words(for: object, capitalized: true) }
        }
        self.init(lines, entries)
        near = own == 0 ? nil : own
    }

    private static func words(for object: GraphObject, capitalized: Bool = false) -> String {
        let kind = object.isView ? "view" : "table"
        return "\(capitalized ? kind.capitalized : kind) \(name(object.key))"
    }

    private static func entry(_ overview: TableGraphOverview) -> Entry {
        let object = overview.object
        func list(_ objects: [GraphObject]) -> String {
            objects.isEmpty ? "none" : "\(objects.count): " + objects.map { name($0.key) }.joined(separator: ", ")
        }
        return Entry(object.isView ? .view : .table, name(object.key)) {
            var lines = [
                words(for: object, capitalized: true),
                "  refers to or reads \(list(overview.dependsOn.map(\.object)))",
                "  referred to or read by \(list(overview.dependents.map(\.object)))",
                "  affected by a change of it, directly or through others \(list(overview.blastRadius))",
            ]
            if !overview.sourcesKnown { lines.append("  What this view reads is not known.") }
            if overview.viewsNotKnown > 0 {
                lines.append("  Views of which it is not known what they read: \(overview.viewsNotKnown). Any of them can depend on it too.")
            }
            return lines.joined(separator: "\n")
        }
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
        if history.isOfOneRoutine { lines.append("Only the changes of one function, procedure or trigger are shown.") }

        var entries: [Entry] = []
        if let detail = history.detail, let mark = history.shown.first(where: { $0.id == detail.markID }) {
            lines.append("Selected: the change of \(Self.time(mark.at)), \(Self.counts(of: mark)).")
            if detail.isFirstRecord { lines.append("It is the first record: its tables and views were there when the app looked for the first time, and are no change.") }
            if detail.isLoading { lines.append("What it did is still being read.") }
            if let failure = detail.failure { lines.append("What it did could not be read: \(reader.error(failure))") }
            entries = detail.groups.groups.map { group in Entry(.object, Self.name(group.id)) { Self.text(of: group, reader) } }
        }
        let own = entries.count
        entries += history.shown.filter { $0.id != history.detail?.markID }.map { mark in
            Entry(.change, Self.time(mark.at)) { "Another change, of \(Self.time(mark.at)): \(Self.counts(of: mark))" }
        }
        self.init(lines, entries)
        near = own == 0 ? nil : own
    }

    private static func name(_ key: SchemaObjectKey) -> String { name(key.database, key.name) }

    private static func counts(of mark: SchemaChangeRecord) -> String {
        let counts = [
            (mark.added, "added"), (mark.changed, "changed"), (mark.removed, "removed"), (mark.relationsAdded, "foreign keys added"),
            (mark.relationsRemoved, "foreign keys removed"), (mark.rulesChanged, "with other constraints or index options"),
            (mark.routineCount, "functions, procedures or triggers added, changed or no longer listed"),
        ]
        let words = counts.filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        let told = words.isEmpty ? "nothing counted" : words.joined(separator: ", ")
        return told + (mark.isAfterMove ? "; before it the connection led to another database, and what differs between the two counts too" : "")
    }

    private static func text(of group: SchemaChangeGroup, _ reader: TabReader) -> String {
        let change = group.change.map { ", \($0)" } ?? ""
        var lines = ["\(name(group.id))\(change)"]
        for row in group.rows {
            let attributes = row.attributes.map { text(of: $0, reader) }.joined(separator: "; ")
            lines.append("  \(row.kind) \(text(of: row.subject, reader))" + (attributes.isEmpty ? "" : ": \(attributes)"))
        }
        return lines.joined(separator: "\n")
    }

    private static func text(of subject: SchemaChangeRow.Subject, _ reader: TabReader) -> String {
        switch subject {
        case .column(let column): "column \(name(column))"
        case .index(let index): "index \(name(index))"
        case .foreignKey(let key): "foreign key \(name(key))"
        // Without a name it is called by its columns or its condition.
        case .constraint(let part, let text): "\(part.rawValue.replacingOccurrences(of: "_", with: " ")) constraint \(plain(text, reader))"
        case .viewQuery: "query of the view"
        case .options: "options of the table or view"
        case .columnOrder: "order of the columns"
        case .earlierDefinitionGone: "definition, whose earlier version is not kept"
        case .unspecified: "definition, in a way the app does not record"
        }
    }

    private static func text(of attribute: SchemaChangeRow.Attribute, _ reader: TabReader) -> String {
        func text(_ value: SchemaChangeRow.Attribute.Value) -> String {
            switch value {
            case .text(let text):
                switch attribute.name {
                case .type: typeName(text)
                // Each can hold a value of the data.
                case .defaultValue, .rule("definition"), .rule("expression"), .rule("filter"), .rule("identity"): reader.own(text)
                case .nullable, .primaryKey, .columns, .unique, .rule: plain(text, reader)
                }
            case .flag(let isOn): isOn ? "yes" : "no"
            case .none where attribute.name == .rule("validated") || attribute.name == .rule("enforced"): "not known"
            case .none: "none"
            case .unreadable: "not readable for this account"
            }
        }
        let title = switch attribute.name {
        case .type: "type"
        case .nullable: "nullable"
        case .defaultValue: "default"
        case .primaryKey: "primary key"
        case .columns: "columns"
        case .unique: "unique"
        case .rule(let fact): fact.replacingOccurrences(of: "_", with: " ")
        }
        return "\(title) from \(text(attribute.before)) to \(text(attribute.after))"
    }

    /// The columns of an index and what a constraint is called by are names,
    /// or an expression, in which a value can stand.
    private static func plain(_ text: String, _ reader: TabReader) -> String {
        let isNames = text.unicodeScalars.allSatisfy { $0.properties.isAlphabetic || $0.properties.numericType != nil || "_$., ".unicodeScalars.contains($0) }
        return isNames ? name(text) : reader.own(text)
    }
}

extension TabFacts.Kind {
    static let query = Self("query", "queries")
    static let object = Self("object")
    static let change = Self("recorded change")
    static let view = Self("view")
}
