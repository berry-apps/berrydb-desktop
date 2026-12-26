import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import Foundation

extension TabFacts {
    // MARK: A table

    init(_ table: TableTabState, _ reader: TabReader) {
        let columns = table.detail?.columns.map(\.name) ?? table.buffer.columns.map(\.name)
        let kind = table.object.kind == .view ? "view" : "table"
        var lines = ["The rows of the \(kind) \(Self.name(table.object.database, table.object.name))."]
        // The rows are of the filter and the sort they were read with. The
        // field can hold another one that was not used yet.
        if let filter = table.loadedFilter { lines.append("Filter: \(reader.own(filter, knowing: columns))") }
        if table.filterClause != table.loadedFilter ?? "" {
            lines.append(table.filterClause.isEmpty
                ? "The filter field was emptied and not applied yet."
                : "Filter typed and not applied yet: \(reader.own(table.filterClause, knowing: columns))")
        }
        if let sort = table.loadedSort { lines.append("Sorted by \(Self.name(sort.column)), \(sort.ascending ? "ascending" : "descending").") }
        lines += Self.state(of: table.buffer, reader, statement: table.loadedFilter, knowing: columns)
        if table.isReadOnlyConnection {
            lines.append("The connection is in read-only mode, so nothing can be changed here.")
        } else if table.detailLoaded, table.pkColumns.isEmpty {
            lines.append("It has no known primary key, so its rows cannot be changed here.")
        }
        lines += Self.stagedChanges(in: table.staging, reader, knowing: columns)
        lines += reader.note(onRows: table.buffer.rowCount)
        self.init(lines, Self.columns(of: table) + Self.rows(of: table.buffer, reader))
    }

    private static func columns(of table: TableTabState) -> [Entry] {
        guard let detail = table.detail else {
            return table.buffer.columns.map { column in
                Entry(.column, column.name) { "\(name(column.name)) \(typeName(column.declaredType))" }
            }
        }
        let parts = detail.columns.map { column in
            Entry(.column, column.name) { Self.column(column, keys: detail.foreignKeys.filter { $0.column == column.name }) }
        }
        let indexes = detail.indexes.map { index in
            Entry(.index, index.name) { "Index \(name(index.name)) on (\(names(index.columns)))" + (index.isUnique ? ", unique" : "") }
        }
        return parts + indexes
    }

    private static func column(_ column: ColumnInfo, keys: [ForeignKeyInfo]) -> String {
        var words = ["\(name(column.name)) \(typeName(column.declaredType))"]
        if column.isPrimaryKey { words.append("primary key") }
        if !column.isNullable, !column.isPrimaryKey { words.append("not null") }
        for key in keys {
            words.append("foreign key to \(name(key.referencedSchema, key.referencedTable)).\(name(key.referencedColumn))")
        }
        return words.joined(separator: ", ")
    }

    /// How many rows are changed and in which columns, and none of the
    /// values.
    private static func stagedChanges(in staging: GridEditStaging, _ reader: TabReader, knowing columns: [String]) -> [String] {
        var lines: [String] = []
        if staging.pendingCount > 0 {
            var updated = 0, deleted = 0, edited: Set<String> = []
            for change in staging.changeSet?.changes ?? [] {
                switch change {
                case .update(_, let cells):
                    updated += 1
                    edited.formUnion(cells.map(\.column))
                case .delete: deleted += 1
                // New rows are held apart until they are saved.
                case .insert: break
                }
            }
            let added = max(staging.pendingCount - updated - deleted, 0)
            let counts = [(updated, "changed"), (added, "added"), (deleted, "deleted")].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
            var line = "Staged and not saved yet: \(counts.joined(separator: ", ")) rows."
            if !edited.isEmpty { line += " Changed columns: \(names(edited.sorted()))." }
            lines.append(line)
        }
        if staging.isApplying { lines.append("The staged changes are being saved now.") }
        if let error = staging.applyError { lines.append("Saving failed: \(reader.error(error, knowing: columns))") }
        return lines
    }

    // MARK: Rows

    /// The number of rows, whether more are left, and the error on show.
    static func state(
        of buffer: ResultBuffer, _ reader: TabReader, statement: String?, knowing columns: [String] = []
    ) -> [String] {
        var lines: [String] = []
        switch buffer.state {
        case .running where buffer.rowCount == 0 && buffer.columns.isEmpty: return ["Nothing is loaded yet: it is still being read."]
        case .running: lines.append("Still being read, \(buffer.rowCount) rows so far.")
        case .cancelled: lines.append("It was stopped after \(buffer.rowCount) rows.")
        case .complete: lines.append("Loaded: \(TabFacts.Kind.row.count(buffer.rowCount)).")
        case .failed(let message):
            let code = buffer.failure?.code
            lines.append("It failed: \(reader.error(buffer.failure?.message ?? message, code: code, of: statement, knowing: columns))")
        }
        if buffer.isCutShort || buffer.stats?.resume != nil { lines.append("There are more rows, which are not loaded.") }
        if let stats = buffer.stats {
            if let affected = stats.rowsAffected { lines.append("Rows affected: \(affected).") }
            lines.append("It took \(seconds(stats.duration)).")
        }
        return lines
    }

    static func rows(of buffer: ResultBuffer, _ reader: TabReader) -> [Entry] {
        let columns = buffer.columns.map { name($0.name) }
        return reader.rows(buffer.rowCount) { [weak buffer] index in
            // The buffer can be read into again before the part is made.
            guard let buffer, buffer.rows.indices.contains(index) else { return "(not loaded any more)" }
            return zip(columns, buffer.rows[index]).map { "\($0) = \(TabReader.value($1))" }.joined(separator: "; ")
        }
    }

    // MARK: Queries

    /// The results beside a query. Its text is given apart from this.
    init(_ document: EditorDocument, _ reader: TabReader) {
        var known: [String] = []
        for columns in document.columnsByTable.values { known += columns }
        for detail in document.tableDetails.values { known += detail.columns.map(\.name) }
        let names = known
        var lines = ["An SQL editor with \(document.text.isEmpty ? "no text" : "text") and \(Kind.result.count(document.results.count))."]
        if document.isRunning { lines.append("Statements are running now.") }
        if document.results.isEmpty { lines.append("Nothing was run here since the tab was opened.") }
        let shown: EditorResult.ID? = switch document.shownTab {
        case .result(let id), .error(let id): id
        case .message, .summary: nil
        }
        // What is on the screen first.
        let numbered = Array(document.results.enumerated())
        let ordered = numbered.filter { $0.element.id == shown } + numbered.filter { $0.element.id != shown }
        var entries: [Entry] = []
        for (index, result) in ordered {
            entries += Self.entries(
                of: result, number: index + 1, isShown: result.id == shown, step: document.pane.selectedSteps[result.id], reader, knowing: names
            )
        }
        if let shownResult = document.results.first(where: { $0.id == shown }), shownResult.plan == nil {
            lines += reader.note(onRows: shownResult.buffer.rowCount)
        }
        self.init(lines, entries)
    }

    private static func entries(
        of result: EditorResult, number: Int, isShown: Bool, step: Int?, _ reader: TabReader, knowing known: [String]
    ) -> [Entry] {
        let columns = result.buffer.columns.map(\.name)
        let head = Entry(.result, "result \(number)") {
            var lines = ["Result \(number)" + (isShown ? ", on the screen now:" : ":")]
            if result.plan == nil {
                lines.append("Statement: \(reader.own(result.sql, knowing: known + columns))")
                lines += state(of: result.buffer, reader, statement: result.sql, knowing: known + columns)
                let types = result.buffer.columns.map { "\(name($0.name)) \(typeName($0.declaredType))" }
                if !types.isEmpty { lines.append("Columns: \(types.joined(separator: ", "))") }
                lines += stagedChanges(in: result.editing.staging, reader, knowing: known + columns)
            }
            if let plan = result.plan, !isShown { lines.append("The plan of: \(reader.own(plan.statement, knowing: known))") }
            return lines.joined(separator: "\n")
        }
        guard isShown else { return [head] }
        if let plan = result.plan {
            let facts = TabFacts(plan, result.buffer, step: step, reader, knowing: known)
            return [head, Entry(.result, "plan") { facts.summary.joined(separator: "\n") }] + facts.entries
        }
        return [head] + rows(of: result.buffer, reader)
    }

    // MARK: Document stores

    /// Points of a collection, or the documents of one.
    init(_ collection: CollectionTabState, _ reader: TabReader) {
        let word = switch collection.kind {
        case .vector: "points"
        case .document, .search: "documents"
        }
        var lines = ["The \(word) of the collection \(Self.name(collection.ref.name))."]
        if !collection.payloadFilterText.isEmpty { lines.append("Filter: \(reader.own(collection.payloadFilterText))") }
        if collection.kind == .vector, !collection.vectorText.isEmpty {
            lines.append("It searches for the \(collection.topK) nearest to a vector.")
        }
        lines += Self.state(of: collection.buffer, reader, statement: nil)
        if let error = collection.writeError { lines.append("The last change failed: \(reader.error(error))") }
        lines += reader.note(onRows: collection.buffer.itemCount)
        self.init(lines, Self.fields(of: collection.buffer) + Self.documents(of: collection.buffer, reader))
    }

    init(_ shell: MongoShellTabState, _ reader: TabReader) {
        var lines = ["A MongoDB shell query with \(Kind.result.count(shell.results.count))."]
        if shell.isRunning { lines.append("Statements are running now.") }
        if shell.results.isEmpty { lines.append("Nothing was run here since the tab was opened.") }
        let shown = shell.results.first { $0.id == shell.selectedResultID } ?? shell.results.last
        var entries: [Entry] = []
        for (index, result) in shell.results.enumerated() {
            entries.append(Entry(.result, "result \(index + 1)") {
                let head = "Result \(index + 1)" + (result.id == shown?.id ? ", on the screen now:" : ":")
                let fields = result.buffer.columns.isEmpty ? [] : ["Fields: \(Self.names(result.buffer.columns))"]
                let state = Self.state(of: result.buffer, reader, statement: result.script)
                return ([head, "Statement: \(reader.own(result.script))"] + state + fields).joined(separator: "\n")
            })
        }
        if let shown {
            lines += reader.note(onRows: shown.buffer.itemCount)
            entries += Self.documents(of: shown.buffer, reader)
        }
        self.init(lines, entries)
    }

    /// A query of a store with one result.
    init(oneResult buffer: DataSourceResultBuffer, of query: String, engine: String, wasRun: Bool, refusal: String?, _ reader: TabReader) {
        var lines = ["A query of \(engine)."]
        if let refusal {
            lines.append("It was not sent: \(reader.error(refusal, of: query))")
        } else if wasRun {
            lines += Self.state(of: buffer, reader, statement: query)
            lines += reader.note(onRows: buffer.itemCount)
        } else {
            lines.append("Nothing was run here since the tab was opened.")
        }
        let entries = wasRun && refusal == nil ? Self.fields(of: buffer) + Self.documents(of: buffer, reader) : []
        self.init(lines, entries)
    }

    private static func state(of buffer: DataSourceResultBuffer, _ reader: TabReader, statement: String?) -> [String] {
        var lines: [String] = []
        switch buffer.state {
        case .running where buffer.itemCount == 0: return ["Nothing is loaded yet: it is still being read, or was not run."]
        case .running: lines.append("Still being read, \(buffer.itemCount) documents so far.")
        case .cancelled: lines.append("It was stopped after \(buffer.itemCount) documents.")
        case .complete: lines.append("Loaded: \(Kind.document.count(buffer.itemCount)).")
        case .failed(let message): lines.append("It failed: \(reader.error(buffer.failure?.message ?? message, of: statement))")
        }
        if let stats = buffer.stats {
            if stats.isCutShort || stats.nextPageToken != nil { lines.append("There are more, which are not loaded.") }
            lines.append("It took \(seconds(stats.duration)).")
        }
        return lines
    }

    private static func fields(of buffer: DataSourceResultBuffer) -> [Entry] {
        buffer.columns.map { field in Entry(.field, field) { "Field \(name(field))" } }
    }

    private static func documents(of buffer: DataSourceResultBuffer, _ reader: TabReader) -> [Entry] {
        reader.rows(buffer.itemCount) { [weak buffer] index in
            guard let buffer, buffer.items.indices.contains(index) else { return "(not loaded any more)" }
            return json(buffer.items[index])
        }
    }

    private static func json(_ document: BerryDocument) -> String {
        let object = document.jsonObject
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return TabReader.shortened("\(object)") }
        return TabReader.shortened(String(decoding: data, as: UTF8.self))
    }
}

extension TabFacts.Kind {
    static let index = Self("index", "indexes")
    static let field = Self("field")
    static let document = Self("document")
}
