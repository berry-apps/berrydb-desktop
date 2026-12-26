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
        of buffer: ResultBuffer, _ reader: TabReader, statement: String?, sentWith values: [TypedParameter] = [],
        knowing columns: [String] = []
    ) -> [String] {
        var lines: [String] = []
        switch buffer.state {
        case .running where buffer.rowCount == 0 && buffer.columns.isEmpty: return ["Nothing is loaded yet: it is still being read."]
        case .running: lines.append("Still being read, \(buffer.rowCount) rows so far.")
        case .cancelled: lines.append("It was stopped after \(buffer.rowCount) rows.")
        case .complete: lines.append("Loaded: \(TabFacts.Kind.row.count(buffer.rowCount)).")
        case .failed(let message):
            let failure = buffer.failure
            let words = reader.error(failure?.message ?? message, code: failure?.code, of: statement, sentWith: values, knowing: columns)
            lines.append("It failed: \(words)")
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
        let names = document.knownColumns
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
        let head = Entry(.result, "result \(number)") {
            var lines = ["Result \(number)" + (isShown ? ", on the screen now:" : ":")]
            if result.plan == nil {
                let statements = reader.statements(knowing: known)
                let given = reader.keepsOwnText ? reader.own(result.sql, limit: .max) : statements.masked(result.sql)
                lines.append("Statement: \(cut(given, to: 4_000))")
                lines += state(of: result.buffer, reader, statement: result.sql, sentWith: result.parameters, knowing: known)
                let types = result.buffer.columns.map { column in
                    let label = reader.label(column.name, knowing: known, statements, of: result.sql, given: given)
                    return "\(name(label)) \(typeName(column.declaredType))"
                }
                if !types.isEmpty { lines.append("Columns: \(types.joined(separator: ", "))") }
                if !result.parameters.isEmpty { lines.append("It ran with values for \(Kind.parameter.count(result.parameters.count)), which are not given.") }
                lines += stagedChanges(in: result.editing.staging, reader, knowing: known)
            }
            if let plan = result.plan, !isShown { lines.append("The plan of: \(reader.own(plan.statement, knowing: known))") }
            return lines.joined(separator: "\n")
        }
        guard isShown else { return [head] }
        if let plan = result.plan {
            let facts = TabFacts(plan, result.buffer, step: step, sentWith: result.parameters, reader, knowing: known)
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
        // The documents are of the filter they were read with. The field can
        // hold another one that was not used yet.
        let applied = collection.shown.filter, typed = collection.filterText
        if let applied { lines.append("Filter: \(reader.own(ExtendedJSON.text(applied)))") }
        if (try? DocumentFilter.parse(typed, kind: collection.kind) == applied) != true {
            lines.append(typed.allSatisfy(\.isWhitespace)
                ? "The filter field was emptied and not applied yet." : "Filter typed and not applied yet: \(reader.own(typed))")
        }
        if let problem = collection.filterProblem { lines.append("The filter was refused: \(reader.error(problem.message, of: typed))") }
        if let sort = collection.shown.sort { lines.append("Sorted by \(Self.name(sort.field)), \(sort.ascending ? "ascending" : "descending").") }
        if collection.kind == .vector, !collection.vectorText.isEmpty {
            lines.append("It searches for the \(collection.topK) nearest to a vector.")
        }
        lines += Self.state(of: collection.buffer, reader, statement: nil)
        if let error = collection.writeError { lines.append("The last change failed: \(reader.error(error))") }
        if let progress = collection.comparisonBeforeDelete {
            lines.append("Before a delete the \(word) are compared with the server: \(progress.compared) of \(progress.total) so far.")
        }
        if collection.wasDeleteStopped { lines.append("The last delete was stopped before anything was deleted.") }
        // The sheet holds values, also of other versions of the document.
        if collection.isEditingDocument {
            lines.append("One of the \(word) is being edited in a sheet and is not saved yet. What the sheet shows is not given.")
        }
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
                guard result.plan == nil else {
                    return [head, "Statement: \(reader.own(result.script))", "The plan of it was asked for, not its documents. The plan is not given."]
                        .joined(separator: "\n")
                }
                let columns = result.buffer.columns
                // A stage can name a field anything, and `$arrayToObject`
                // takes the names from values of the documents.
                let listed = reader.keepsOwnText ? Self.names(columns) : "\(columns.count), their names are kept back"
                let fields = columns.isEmpty ? [] : ["Fields: \(listed)"]
                let state = Self.state(of: result.buffer, reader, statement: result.script)
                return ([head, "Statement: \(reader.own(result.script))"] + state + fields).joined(separator: "\n")
            })
        }
        if let shown, shown.plan == nil {
            lines += reader.note(onRows: shown.buffer.itemCount)
            entries += Self.documents(of: shown.buffer, reader)
        }
        self.init(lines, entries)
    }

    /// Said of a result once the tab holds another text.
    static let isOfEarlierText = "This is the answer to an earlier text: the one in the tab was changed since and not run."

    /// A query of a store with one result.
    /// - Parameter ran: The text the result is of, where it can be another one
    ///   than `query`.
    init(
        oneResult buffer: DataSourceResultBuffer, of query: String, ran: String? = nil, engine: String, wasRun: Bool, refusal: String?,
        _ reader: TabReader
    ) {
        var lines = ["A query of \(engine)."]
        if let refusal {
            lines.append("It was not sent: \(reader.error(refusal, of: query))")
        } else if wasRun {
            lines += Self.state(of: buffer, reader, statement: ran ?? query)
            if let ran, ran != query { lines.append(Self.isOfEarlierText) }
            lines += reader.note(onRows: buffer.itemCount)
        } else {
            lines.append("Nothing was run here since the tab was opened.")
        }
        // As in the shell, a query can make names of its own.
        let fields = reader.keepsOwnText ? Self.fields(of: buffer) : []
        let entries = wasRun && refusal == nil ? fields + Self.documents(of: buffer, reader) : []
        self.init(lines, entries)
    }

    /// A query of Elasticsearch. ES|QL gives rows, any other one documents.
    init(_ search: ElasticsearchQueryTabState, _ reader: TabReader) {
        let wasRun = search.isRunning || !search.ranText.isEmpty
        guard search.ranESQL, wasRun, search.lastError == nil else {
            self.init(
                oneResult: search.buffer, of: search.rawJSON, ran: search.ranText, engine: "Elasticsearch", wasRun: wasRun,
                refusal: search.lastError, reader
            )
            if wasRun, search.buffer.stats?.aggregations != nil { summary.append("It also has aggregations, which are not given.") }
            return
        }
        let columns = search.rows.columns
        var lines = ["A query of Elasticsearch, written in ES|QL."]
        lines += Self.state(of: search.rows, reader, statement: search.ranText)
        if search.ranText != search.rawJSON { lines.append(Self.isOfEarlierText) }
        lines += reader.note(onRows: search.rows.rowCount)
        // As in the shell, a query can make names of its own.
        let listed = reader.keepsOwnText ? columns : []
        if listed.count < columns.count { lines.append("Columns: \(columns.count), their names are kept back.") }
        let fields = listed.map { column in Entry(.column, column.name) { "\(Self.name(column.name)) \(Self.typeName(column.declaredType))" } }
        self.init(lines, fields + Self.rows(of: search.rows, reader))
    }

    /// Requests to the item API of DynamoDB. Each holds the values it looks
    /// for or writes, so without the user's own text only its table is named.
    init(_ tab: DynamoDBQueryTabState, _ reader: TabReader) {
        let table = tab.form.table
        var lines = ["Requests to the item API of DynamoDB, \(tab.mode == .form ? "typed in a form" : "typed as JSON")."]
        let typed = tab.mode == .json ? tab.json : (try? tab.form.request(details: tab.details[table]))?.text
        if tab.mode == .form, !table.isEmpty { lines.append("Table: \(Self.name(table)).") }
        if let typed, !typed.isEmpty {
            lines.append(reader.keepsOwnText ? "Request: \(reader.own(typed))" : "The request is kept back.")
        } else if tab.mode == .form, tab.detailsErrors[table] != nil {
            lines.append("The keys of the table could not be read, so the form makes no request.")
        } else {
            lines.append("The request is not complete.")
        }
        lines += Self.state(of: tab, typed: typed, reader)
        let shown = tab.buffer.rowCount
        lines += reader.note(onRows: shown)
        // An attribute can be named by a value.
        let names = tab.buffer.columns.map(\.name)
        if !names.isEmpty, !reader.keepsOwnText { lines.append("Attributes: \(names.count), their names are kept back.") }
        let attributes = reader.keepsOwnText ? names.map { name in Entry(.column, name) { "Attribute \(Self.name(name))" } } : []
        self.init(lines, attributes + Self.rows(of: tab.buffer, reader))
    }

    private static func state(of tab: DynamoDBQueryTabState, typed: String?, _ reader: TabReader) -> [String] {
        var lines: [String] = []
        if tab.pendingScan != nil { lines.append("A Scan waits until the user confirms it.") }
        if tab.problem != nil { lines.append("The request was not sent: it cannot be sent as it is typed.") }
        if tab.isRunning { lines.append("A request is running now.") }
        if let ran = tab.ran {
            lines.append("The last answer is of a \(ran.operation.rawValue) of the table \(name(ran.table)), with \(Kind.item.count(tab.items.count)).")
            if tab.nextKey != nil { lines.append("There are more items, which are not loaded.") }
            if typed.flatMap({ try? DynamoDBItemRequest(text: $0) }) != ran { lines.append(isOfEarlierText) }
        }
        switch tab.outcome {
        case .stopped?: lines.append("The last request was stopped.")
        case .notSent?: lines.append("The last request was stopped before it was sent.")
        case .notApproved?: lines.append("The last write was not approved, so it was not sent.")
        case .written(let operation)?: lines.append("The last write was done: \(operation.rawValue).")
        case nil: break
        }
        if let failure = tab.failure { lines.append("The last request failed: \(reader.error(failure.message, code: failure.code, of: typed))") }
        if let error = tab.pageError { lines.append("The next page could not be read: \(reader.error(error, of: typed))") }
        if lines.isEmpty { lines.append("Nothing was run here since the tab was opened.") }
        return lines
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
        switch buffer.page {
        case .none: break
        case .loading(let isNext): lines.append(isNext ? "More are being read." : "They are being read again.")
        case .stopped(let isNext): lines.append("Reading \(isNext ? "more" : "them again") was stopped.")
        case .failed(let failure, let isNext): lines.append("Reading \(isNext ? "more" : "them again") failed: \(reader.error(failure.message, code: failure.code))")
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
    static let parameter = Self("parameter")
    static let document = Self("document")
    static let item = Self("item")
}
