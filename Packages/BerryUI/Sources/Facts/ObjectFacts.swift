import BerryAI
import BerryCore
import BerryDriverKit
import BerryGraph
import Foundation

extension TabFacts {
    /// What a table, view, routine or trigger is, and its definition. The
    /// source of a function or procedure is left out, as `get_schema` leaves
    /// it out.
    init(_ tab: ObjectTabState, _ reader: TabReader) {
        let object = tab.object, detail = tab.detail.value
        let known = (detail?.columns ?? []).map(\.name)
        let shown = tab.section == .overview ? "overview" : "definition"
        var lines = ["The details of the \(object.kind.rawValue) \(Self.name(object.database, object.name)). The \(shown) is on the screen."]
        if tab.isGone { lines.append("The database does not list it any more: it was dropped or renamed. What is given was read before.") }
        if tab.isReading { lines.append("It is being read now.") }
        if tab.waiting != nil {
            lines.append("A transaction of the user is open, so it is not read again by itself. What is given may be from before a change.")
        } else if let isIncluded = tab.includesOpenChanges {
            lines.append("The \(shown) was read \(isIncluded ? "with" : "without") the changes of the open transaction.")
        }
        if let failure = tab.failure {
            lines.append("The last reading failed: \(reader.error(failure.message, code: failure.code, knowing: known))")
        }
        // Each part is read on its own, so each has its own time.
        let times: [(String, Date?)] = [
            ("Columns and indexes", tab.detail.readAt), ("Foreign keys", tab.keys.readAt), ("Definition", tab.definition.readAt),
        ]
        for case (let part, let readAt?) in times { lines.append("\(part) read \(Self.time(readAt)).") }
        if tab.driver == .dynamodb {
            lines.append("The columns are only the attributes of keys and indexes. DynamoDB describes no others.")
        }
        if tab.hasRows {
            lines += Self.numbers(of: tab, reader)
            lines += Self.counted(on: tab)
        } else if tab.section == .overview {
            // The page also names the account that it runs as.
            lines.append("What it uses and its properties are on the screen and are not given.")
        }

        var entries: [Entry] = []
        switch object.kind {
        case .function, .procedure: lines.append("The source of a function or procedure is not given.")
        case .table, .view, .trigger, .index:
            guard var text = tab.definition.value, !text.isEmpty else { break }
            text = QueryToolExecutor.withoutAccounts(text)
            if object.kind == .trigger {
                // MySQL gives the body without the words that tell a trigger.
                guard let masked = SQLSecretRedactor.redact(routine: text, driver: tab.driver) else {
                    lines.append("The definition is not given: where its quotes end is not clear.")
                    break
                }
                text = masked
            }
            let definition = text
            entries.append(Entry(.text, "definition") { "Definition: \(reader.own(definition, knowing: known, limit: 12_000))" })
        }
        for column in detail?.columns ?? [] {
            entries.append(Entry(.column, column.name) {
                var words = ["Column \(Self.name(column.name)) \(Self.typeName(column.declaredType))"]
                if column.isPrimaryKey { words.append("primary key") }
                if !column.isNullable { words.append("not null") }
                if let value = column.defaultValue { words.append("default \(reader.own(value, knowing: known))") }
                return words.joined(separator: ", ")
            })
        }
        for index in detail?.indexes ?? [] {
            entries.append(Entry(.index, index.name) {
                "Index \(Self.name(index.name)) on (\(Self.names(index.columns)))" + (index.isUnique ? ", unique" : "")
            })
        }
        if let keys = tab.keys.value {
            // A key of the table to itself is in both lists.
            let others = keys.incoming.filter { $0.source != $0.target }
            entries += (keys.outgoing + others).map { Self.key($0) }
        }
        self.init(lines, entries)
    }

    private static func numbers(of tab: ObjectTabState, _ reader: TabReader) -> [String] {
        guard let stats = tab.stats.value else { return [rowsWithoutNumbers(of: tab)] }
        var lines: [String] = []
        if let readAt = tab.stats.readAt { lines.append("The numbers were read \(time(readAt)).") }
        if let partitions = stats.partitionCount {
            lines.append("The table is partitioned. Rows and size are those of its \(partitions) partitions together.")
        }
        if let rows = stats.estimatedRowCount {
            let basis = switch (stats.rowEvidence.count, stats.rowEvidence.source) {
            case (.sample, _): "worked out from a sample of the rows."
            case (.atLeast, _): "from a count that ended early, so there can be more."
            case (_, .emptyStorage?): "since no data is stored."
            case (_, .tableCount?): "a count that the table keeps."
            case (_, .catalog?): "read from the catalog of the server."
            case (_, .counters?): "from the counters of the server."
            case (_, .names?): "concluded from names and types."
            case (_, .definitionText?): "found by the app in the text of a definition."
            case (_, .unknown?): "from a source that this version of the app does not know."
            case (.exact, _): "counted."
            case (.estimate, _), (.notCounted, _): "an estimate of the database."
            }
            lines.append("Rows: \(rows), \(basis)")
        } else {
            let reason = FindingWords.reason(ObjectText.reasonForNoRows(of: tab.object, on: tab.driver, stats), in: .english)
            lines.append("The number of rows is not known. \(reason)" + (reason.hasSuffix(".") ? "" : "."))
        }
        if let size = stats.sizeBytes { lines.append("Size: \(size) bytes.") }
        if let engine = stats.engine { lines.append("Engine: \(engine).") }
        // That of a table on another server can say where the server is.
        let isRemote = QueryToolExecutor.remoteEngines.contains(stats.engine?.uppercased() ?? "")
        if !isRemote, case .text(let comment) = tab.comment { lines.append("Comment: \(reader.words(comment))") }
        return lines
    }

    /// What the user had counted. Numbers alone: a reading can also hold
    /// values of rows, and they are never given.
    private static func counted(on tab: ObjectTabState) -> [String] {
        var lines = tab.counted.compactMap { kept -> String? in
            guard let rows = kept.number.value else { return nil }
            let when = kept.number.evidence.readAt(by: Date()).map { "at \(time($0))" } ?? "at a time that is not known"
            let words = kept.number.evidence.count == .exact
                ? "The user had the rows counted: \(rows), \(when)."
                : "A count that the user began ended early \(when): at least \(rows) rows."
            return words + (kept.hasChanged(since: tab.detail.value?.columns) ? " The columns of the table have changed since." : "")
        }
        if tab.rowCount?.isRunning == true { lines.append("The rows are being counted now.") }
        return lines
    }

    /// What the page says of the rows when the numbers were not read.
    private static func rowsWithoutNumbers(of tab: ObjectTabState) -> String {
        if tab.uncounted != nil, let passed = tab.passedRows {
            return passed.isComplete
                ? "Rows: \(passed.count), counted. The size was not read."
                : "Rows: at least \(passed.count). The count ended early, so there can be more."
        }
        return tab.counted.isEmpty
            ? "The number of rows is not known: it was not counted or could not be read."
            : "The database gave no number of rows."
    }

    private static func key(_ key: ForeignKeyConstraint) -> Entry {
        let source = name(key.source.database, key.source.name)
        let target = key.isTargetKnown ? name(key.target.database, key.target.name) : "a table this account may not see"
        let columns = names(key.pairs.map(\.column))
        let rest = key.isWhole ? "" : ". This account may not see all of the columns of the key"
        return Entry(.key, key.name ?? source) { "Foreign key of \(source) (\(columns)) to \(target)\(rest)" }
    }

    /// What a chart is drawn from. The names of its groups and the numbers on
    /// its axes are values of rows, so its points are left out.
    init(_ tab: ChartTabState, _ reader: TabReader) {
        let source = tab.source, model = tab.model, columns = model.columns
        let statements = reader.statements(knowing: [])
        let given = reader.keepsOwnText ? reader.own(source.statement) : statements.masked(source.statement)
        func column(_ index: Int) -> String {
            guard columns.indices.contains(index) else { return "a column that is gone" }
            return Self.name(reader.label(columns[index], knowing: [], statements, of: source.statement, given: given))
        }
        var lines = ["A \(model.drawn.kind.rawValue) chart of \(Kind.row.count(source.rowCount)) of a query result."]
        if let readAt = source.readAt {
            lines.append("The rows were read \(Self.time(readAt)).")
        } else {
            lines.append("When the rows were read is not known.")
        }
        if source.isCutOff { lines.append("The query may have more rows, which are not in the chart.") }
        lines.append("Beginning of the statement: \(Self.cut(given, to: 4_000))")
        if model.drawn.kind == .histogram {
            lines.append("It counts the values of \(column(model.drawn.y)).")
        } else {
            let combined = model.drawn.combine == .none ? "every row by itself" : "the \(model.drawn.combine.rawValue) of the rows with one X value"
            lines.append("X: \(column(model.drawn.x)). Y: \(column(model.drawn.y)), \(combined).")
        }
        if let split = model.drawn.split { lines.append("Split by \(column(split)).") }
        if let newer = tab.newerResult { lines.append(Self.words(for: tab.offer(of: newer))) }
        if let chart = model.chart {
            lines.append("Points: \(chart.points.count). Rows without a value, left out: \(chart.rowsLeftOut).")
            lines.append("What the points show is not given. The query tab has the rows.")
        } else {
            lines.append("It is not drawn yet.")
        }
        self.init(lines)
    }

    private static func words(for offer: ChartOffer) -> String {
        switch offer {
        case .changed: "The rows of this result have changed since. The chart does not show that."
        case .runAgain: "The query was run again since. The chart does not show the newer rows."
        case .otherStatement: "The query tab has the result of another statement now, which the chart does not show."
        }
    }
}
