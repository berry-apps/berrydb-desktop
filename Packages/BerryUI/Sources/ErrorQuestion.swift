import BerryCore
import BerryDriverKit
import Foundation

/// A change of a tab's text that its editor makes as one step of undo.
struct PendingEdit: Equatable {
    let range: NSRange
    let old: String
    let new: String
}

/// A tab whose failed statement the assistant can explain and correct.
@MainActor
protocol FailedQueryTab: AnyObject {
    var pendingEdit: PendingEdit? { get set }
    /// Where the statement still stands in the text of the tab, nil when it
    /// is gone or nothing tells which of several it was.
    func range(of query: FailedQuery) -> NSRange?
    /// The text the edit is made in.
    var editedText: String { get }
    /// Shows that text, where a tab can hide it.
    func showEditedText()
    func openInNewTab(_ statement: String, of workspace: WorkspaceViewModel)
}

/// A statement that failed and what is known about it here. Nothing of it
/// leaves the Mac before `ErrorQuestion` made a text of it.
@MainActor
struct FailedQuery {
    /// The same for as long as the same failure is shown.
    let id: AnyHashable
    let tab: any FailedQueryTab
    let statement: String
    let language: ValueMask.Language
    let engine: String
    let failure: QueryFailure
    /// The word the server stopped at.
    var marked: String?
    /// The tables or collections of the connection. Read late: this is made
    /// on every update of the view, and there can be thousands.
    let names: @MainActor () -> [String]
    /// The version of the server and the tables of the statement. Read only
    /// once the user looks at the question or asks it.
    var details: @MainActor () async -> (version: String?, tables: [TableDetail]) = { (nil, []) }

    /// Longer ones are not sent: most of the text would be data.
    static let statementLimit = 32 * 1024
    var isTooLong: Bool { statement.utf8.count > Self.statementLimit }

    func question() async -> ErrorQuestion {
        let read = await details()
        return ErrorQuestion(
            statement: statement, language: language, engine: engine, version: read.version, failure: failure, marked: marked,
            tables: read.tables, names: names()
        )
    }
}

/// What the assistant is asked about a failed statement. `content` is the only
/// place that makes the text, for the preview as for the message.
struct ErrorQuestion {
    enum Kind: CaseIterable { case explain, fix }

    let statement: String
    let language: ValueMask.Language
    let engine: String
    var version: String?
    let failure: QueryFailure
    var marked: String?
    var tables: [TableDetail] = []
    var names: [String] = []
    var answersIn = berryModuleBundle.preferredLocalizations.first

    /// The text and what puts the values back into the answer.
    struct Content {
        let text: String
        /// The statement as it stands in `text`.
        let statement: String
        fileprivate let mask: ValueMask
        fileprivate let original: String
        fileprivate let language: ValueMask.Language
    }

    /// Behind the kept text of a question that was sent with the values,
    /// which the conversation does not keep.
    static let valuesNote = "The question was sent with the values."

    /// Whether it is about an account, a password or a key. Its values are
    /// never sent then: nothing tells for sure which of them is the secret.
    var isAboutSecrets: Bool {
        let fields = failure.fields
        let texts = [statement, failure.message, fields?.detail, fields?.hint, fields?.context, fields?.internalQuery].compactMap(\.self)
        return texts.contains(where: ValueMask.isAboutSecrets)
    }

    private static let tableLimit = 8, columnLimit = 100, nameLimit = 100

    func content(_ kind: Kind, includingValues: Bool = false) -> Content {
        let includingValues = includingValues && !isAboutSecrets
        let source: String
        if case .sql(let driver) = language { source = SQLSecretRedactor.redact(statement, driver: driver) } else { source = statement }
        let fields = failure.fields
        var known = names + [fields?.schema, fields?.table, fields?.column, fields?.constraint, fields?.dataType, fields?.procedure]
            .compactMap(\.self)
        for table in tables {
            known += [table.ref.database, table.ref.name].compactMap(\.self) + table.columns.map(\.name) + table.indexes.map(\.name)
            known += table.foreignKeys.flatMap { [$0.referencedTable, $0.referencedColumn] }
        }
        var mask = ValueMask(names: known, avoiding: [source, failure.message], keepsValues: includingValues)
        let sent = mask.mask(statement: source, in: language)
        var sections = [Self.request(kind, answersIn: answersIn)]
        if !includingValues {
            sections.append("A word such as VALUE_1 stands for a value that was left out, and the same word for the same value. Keep these words as they are.")
        }
        sections.append("Engine: " + [engine, version].compactMap(\.self).joined(separator: " "))
        sections.append("Statement:\n```\n\(sent)\n```")
        if let rest = mask.rest {
            sections.append("\(rest) stands for the rest of the statement, from the first value in quotes on. A quote in it does not close where it should, as when a value holds a quote that is not escaped.")
        }
        sections.append("Error:\n" + error(with: &mask))
        let described = structure()
        if !described.isEmpty { sections.append(described) }
        return Content(text: sections.joined(separator: "\n\n"), statement: sent, mask: mask, original: statement, language: language)
    }

    fileprivate static func request(_ kind: Kind, answersIn code: String?) -> String {
        let task = switch kind {
        case .explain:
            "This statement failed. Explain in a few short sentences what went wrong, where in the statement, and what usually causes it. If the cause cannot be told from what is here, say so."
        case .fix:
            "This statement failed. If the cause is clear, say in one or two sentences what was wrong, then write the whole corrected statement in one code block, with no other code block in the answer. Change only what the error requires. If the cause cannot be told from what is here, say so and write no code block."
        }
        guard let code, !code.hasPrefix("en"), let name = Locale(identifier: "en").localizedString(forLanguageCode: code) else { return task }
        return task + " Answer in \(name)."
    }

    private func error(with mask: inout ValueMask) -> String {
        var lines = [mask.mask(message: failure.message)]
        if let marked, !marked.isEmpty { lines.append("Stopped at: " + mask.mask(message: "\"\(marked)\"")) }
        guard let fields = failure.fields else { return lines.joined(separator: "\n") }
        for (label, value) in [("Detail", fields.detail), ("Hint", fields.hint), ("Context", fields.context)] {
            if let value { lines.append("\(label): " + mask.mask(message: value)) }
        }
        if let query = fields.internalQuery {
            lines.append("Internal query: " + mask.mask(statement: String(query.prefix(4_000)), in: language))
        }
        let table = [fields.schema, fields.table].compactMap(\.self).joined(separator: ".")
        let procedure = [fields.procedure, fields.procedureLine.map { "line \($0)" }].compactMap(\.self).joined(separator: ", ")
        let names: [(String, String?)] = [
            ("Table", table), ("Column", fields.column), ("Constraint", fields.constraint), ("Data type", fields.dataType),
            ("Procedure", procedure), ("Code", failure.code), ("SQLSTATE", fields.sqlState),
        ]
        for (label, value) in names {
            if let value, !value.isEmpty { lines.append("\(label): \(value)") }
        }
        return lines.joined(separator: "\n")
    }

    nonisolated(unsafe) private static let missing =
        /(?i)no such|does(?:n't| not) exist|invalid object name|not found|unknown (?:table|collection|index)/

    /// The tables of the statement, or the names there are when the server
    /// misses one.
    private func structure() -> String {
        guard !tables.isEmpty else {
            guard failure.message.contains(Self.missing) else { return "" }
            let label = language == .script ? "Collections: " : "Tables: "
            let more = names.count > Self.nameLimit ? ", and \(names.count - Self.nameLimit) more" : ""
            return names.isEmpty ? "" : label + names.prefix(Self.nameLimit).joined(separator: ", ") + more
        }
        return tables.prefix(Self.tableLimit).map { table in
            var lines = ["Table " + [table.ref.database, table.ref.name].compactMap(\.self).joined(separator: ".") + ":"]
            for column in table.columns.prefix(Self.columnLimit) {
                // The labels of an ENUM are data.
                let type = column.declaredType.prefix { $0 != "'" }
                var line = "- \(column.name) \(type)"
                if !column.isNullable { line += ", not null" }
                if column.isPrimaryKey { line += ", primary key" }
                lines.append(line)
            }
            if table.columns.count > Self.columnLimit { lines.append("- and \(table.columns.count - Self.columnLimit) more columns") }
            for index in table.indexes where index.isUnique && !index.columns.contains(where: { $0.contains("'") }) {
                lines.append("- unique \(index.name) (\(index.columns.joined(separator: ", ")))")
            }
            for key in table.foreignKeys { lines.append("- foreign key \(key.column) to \(key.referencedTable).\(key.referencedColumn)") }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }
}

extension ErrorQuestion.Kind {
    /// The kind of a question the conversation holds, nil for any other
    /// message.
    init?(asking text: String) {
        guard let kind = Self.allCases.first(where: { text.hasPrefix(ErrorQuestion.request($0, answersIn: nil)) }) else { return nil }
        self = kind
    }
}

extension ErrorQuestion.Content {
    /// The corrected statement in `answer` with its values. Nil when the
    /// answer has none, or more than one to choose from, or one that is not
    /// surely what the assistant meant.
    func correction(in answer: String) -> String? {
        let lines = answer.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let fences = lines.indices.filter { lines[$0].trimmingCharacters(in: .whitespaces).hasPrefix("```") }
        guard fences.count == 2 else { return nil }
        let code = lines[(fences[0] + 1)..<fences[1]].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, var statement = mask.restore(code, in: language) else { return nil }
        if case .sql(let driver) = language {
            guard let statements = try? StatementSplitter.split(statement, driver: driver), statements.count == 1 else { return nil }
            statement = statements[0].sql
        }
        func words(_ text: String) -> [Substring] { text.split(whereSeparator: \.isWhitespace) }
        return words(statement) == words(original) ? nil : statement
    }
}

/// The lines of two texts, those only one of them has marked.
enum LineChange: Equatable {
    case same(String), removed(String), added(String)

    static func changes(from old: String, to new: String) -> [LineChange] {
        let old = old.components(separatedBy: "\n"), new = new.components(separatedBy: "\n")
        var removed: Set<Int> = [], added: Set<Int> = []
        for change in new.difference(from: old) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): added.insert(offset)
            }
        }
        var changes: [LineChange] = [], (from, to) = (0, 0)
        while from < old.count || to < new.count {
            if removed.contains(from) {
                changes.append(.removed(old[from]))
                from += 1
            } else if added.contains(to) {
                changes.append(.added(new[to]))
                to += 1
            } else {
                changes.append(.same(new[to]))
                (from, to) = (from + 1, to + 1)
            }
        }
        return changes
    }
}

// MARK: - Tabs

extension FailedQueryTab {
    func showEditedText() {}

    /// Puts `new` in the place of the failed statement. False when that is
    /// gone. Nothing runs.
    func replaceStatement(of query: FailedQuery, with new: String) -> Bool {
        guard let range = self.range(of: query) else { return false }
        showEditedText()
        pendingEdit = PendingEdit(range: range, old: (editedText as NSString).substring(with: range), new: new)
        return true
    }
}

extension WorkspaceTab {
    var failedQueryTab: (any FailedQueryTab)? {
        switch self {
        case .editor(let document): document
        case .mongoShell(let state): state
        case .qdrantQuery(let state): state
        case .elasticsearchQuery(let state): state
        default: nil
        }
    }
}

extension DataSourceSession {
    @MainActor
    func failedQuery(
        id: AnyHashable, in tab: any FailedQueryTab, statement: String, failure: QueryFailure, collections: [String]
    ) -> FailedQuery {
        FailedQuery(
            id: id, tab: tab, statement: statement, language: .script, engine: driverDisplayName, failure: failure, names: { collections }
        )
    }
}

extension EditorDocument: FailedQueryTab {
    /// The mark says which one it was, also when only a part of a statement
    /// ran. An edit of the statement removes it.
    func range(of query: FailedQuery) -> NSRange? {
        guard case .sql(let driver) = query.language else { return nil }
        let whole = text as NSString, length = (query.statement as NSString).length
        if let end = errorMark?.statement.upperBound, end >= length, end <= whole.length {
            let range = NSRange(location: end - length, length: length)
            if whole.substring(with: range) == query.statement { return range }
        }
        let same = (try? StatementSplitter.split(text, driver: driver).filter { $0.sql == query.statement }) ?? []
        return same.count == 1 ? same[0].range : nil
    }

    var editedText: String { text }

    func openInNewTab(_ statement: String, of workspace: WorkspaceViewModel) { workspace.newEditorTab(text: statement) }

    /// The details of `refs` that are not here yet, for completion and for a
    /// question about an error.
    func loadDetails(of refs: [TableRef], objects: [SchemaObject], catalog: SchemaCatalog) async {
        for ref in refs where tableDetails[ref] == nil {
            guard !Task.isCancelled else { return }
            var resolved = ref
            if ref.database == nil {
                let same = objects.filter { $0.kind.isRelational && $0.name.caseInsensitiveCompare(ref.name) == .orderedSame }
                guard same.count == 1 else { continue }
                resolved = TableRef(database: same[0].database, name: same[0].name)
            }
            guard tableDetails[resolved] == nil, let detail = try? await catalog.tableDetail(resolved, quietly: true) else { continue }
            tableDetails[resolved] = detail
            columnsByTable[resolved.name] = detail.columns.map(\.name)
        }
    }

    /// What the assistant can be asked about the statement that failed. Nil
    /// for a text that was not sent, whose message says what to change.
    func failedQuery(on session: Session?, objects: [SchemaObject], catalog: SchemaCatalog?) -> FailedQuery? {
        guard let failed = failedResult, let failure = failed.failure, !failed.isRefused, let session else { return nil }
        let statement = failed.sql, driver = session.config.driver
        return FailedQuery(
            id: failed.id, tab: self, statement: statement, language: .sql(driver), engine: session.driverDisplayName,
            failure: failure, marked: failurePlace?.marked, names: { objects.filter(\.kind.isRelational).map(\.name) }
        ) { [weak self] in
            var version: String?, isDone = false
            let refs = CompletionProvider.referencedTableRefs(statement: statement, objects: objects)
            let reading = Task { @MainActor in
                if let catalog { await self?.loadDetails(of: refs, objects: objects, catalog: catalog) }
                if !Task.isCancelled { version = try? await BackupService.serverVersion(of: session, isBackground: true) }
                isDone = true
            }
            // The connection can be busy with another tab for minutes, and
            // the question is of use without what it would answer.
            for _ in 0..<30 where !isDone { try? await Task.sleep(nanoseconds: 100_000_000) }
            reading.cancel()
            let details = self?.tableDetails ?? [:]
            let names = Set(refs.map { $0.name.lowercased() })
            let tables = details.values.filter { detail in
                names.contains(detail.ref.name.lowercased())
                    && !refs.contains { $0.name == detail.ref.name && $0.database != nil && $0.database != detail.ref.database }
            }
            return (version == "unknown" ? nil : version, tables.sorted { ($0.ref.database ?? "", $0.ref.name) < ($1.ref.database ?? "", $1.ref.name) })
        }
    }
}

extension MongoShellTabState: FailedQueryTab {
    func range(of query: FailedQuery) -> NSRange? {
        let whole = text as NSString
        let first = whole.range(of: query.statement), last = whole.range(of: query.statement, options: .backwards)
        return first.length > 0 && first == last ? first : nil
    }

    var editedText: String { text }

    func openInNewTab(_ statement: String, of workspace: WorkspaceViewModel) { workspace.newMongoShellTab(text: statement) }
}

extension QdrantQueryTabState: FailedQueryTab {
    /// The form still says the same when it writes the text that ran.
    func range(of query: FailedQuery) -> NSRange? {
        guard (mode == .form ? formJSON : rawJSON) == query.statement else { return nil }
        return NSRange(location: 0, length: (query.statement as NSString).length)
    }

    var editedText: String { rawJSON }

    /// Only the JSON editor can make the edit.
    func showEditedText() {
        if mode == .form { syncFormToJSON() }
        mode = .json
    }

    func openInNewTab(_ statement: String, of workspace: WorkspaceViewModel) {
        workspace.newQdrantQueryTab(rawJSON: statement)
        // The form shows no text that it cannot read.
        if case .qdrantQuery(let state)? = workspace.activeTab { state.mode = .json }
    }
}

extension ElasticsearchQueryTabState: FailedQueryTab {
    func range(of query: FailedQuery) -> NSRange? {
        rawJSON == query.statement ? NSRange(location: 0, length: (rawJSON as NSString).length) : nil
    }

    var editedText: String { rawJSON }

    func openInNewTab(_ statement: String, of workspace: WorkspaceViewModel) { workspace.newElasticsearchQueryTab(rawJSON: statement) }
}
