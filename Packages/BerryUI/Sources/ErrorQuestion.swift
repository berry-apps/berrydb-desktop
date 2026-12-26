import BerryCore
import BerryDataSourceKit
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
    /// The tables or collections of the connection, and what else has a name
    /// there. Read late: this is made on every update of the view, and there
    /// can be thousands.
    let names: @MainActor () -> (tables: [String], others: [String])
    /// The version of the server and the tables of the statement. Read only
    /// once the user looks at the question or asks it.
    var details: @MainActor () async -> (version: String?, tables: [TableDetail]) = { (nil, []) }

    /// Longer ones are not sent: most of the text would be data.
    static let statementLimit = 32 * 1024
    var isTooLong: Bool { statement.utf8.count > Self.statementLimit }

    func question() async -> ErrorQuestion {
        let read = await details(), known = names()
        return ErrorQuestion(
            statement: statement, language: language, engine: engine, version: read.version, failure: failure, marked: marked,
            tables: read.tables, names: known.tables, otherNames: known.others
        )
    }
}

/// What the assistant is asked about a failed statement. `content` is the only
/// place that makes the text, for the preview as for the message. It reads the
/// whole statement, which takes too long for the main actor.
struct ErrorQuestion: Sendable {
    enum Kind: CaseIterable { case explain, fix }

    let statement: String
    let language: ValueMask.Language
    let engine: String
    var version: String?
    let failure: QueryFailure
    var marked: String?
    var tables: [TableDetail] = []
    var names: [String] = []
    var otherNames: [String] = []
    var answersIn = berryModuleBundle.preferredLocalizations.first

    /// The text and what puts the values back into the answer.
    struct Content: Sendable {
        /// What is known about the failure, which a user wants to check.
        let facts: String
        /// The same for every question, apart from the words it explains.
        let instructions: String
        var text: String { facts + "\n\n" + instructions }
        /// The statement as it stands in `text`. Empty when it cannot be sent.
        let statement: String
        fileprivate let mask: ValueMask
        fileprivate let original: String
        fileprivate let language: ValueMask.Language
    }

    /// Behind the kept text of a question that was sent with the values,
    /// which the conversation does not keep.
    static let valuesNote = "The question was sent with the values."

    /// Whether it is about accounts, passwords, keys, tokens or attached
    /// files. No question is made of it then: nothing tells for sure what in
    /// it is the secret.
    static func isAboutSecrets(_ statement: String, _ failure: QueryFailure) async -> Bool {
        let fields = failure.fields
        let messages = [failure.message, fields?.detail, fields?.hint, fields?.context].compactMap(\.self)
        return [statement, fields?.internalQuery.map(Self.start(of:)) ?? ""].contains { ValueMask.isAboutSecrets($0) }
            || messages.contains { ValueMask.isAboutSecrets($0, isMessage: true) }
    }

    private static let tableLimit = 8, columnLimit = 100, nameLimit = 20
    private static func start(of query: String) -> String { String(query.prefix(4_000)) }

    /// Every name of the schema that is known here.
    var knownNames: [String] {
        var known = names + otherNames
        for table in tables {
            known += [table.ref.database, table.ref.name].compactMap(\.self) + table.columns.map(\.name) + table.indexes.map(\.name)
            known += table.foreignKeys.flatMap { [$0.referencedTable, $0.referencedColumn] }
        }
        return known
    }

    /// Nil when nothing about the statement is sent.
    func content(_ kind: Kind, includingValues: Bool = false) async -> Content? {
        guard await !Self.isAboutSecrets(statement, failure) else { return nil }
        var mask = ValueMask(names: knownNames, language: language, keepsValues: includingValues)
        var facts = [kind.heading], words = ""
        let server = "Engine: " + [engine, version].compactMap(\.self).joined(separator: " ")
        let codes = [("Code", failure.code), ("SQLSTATE", failure.fields?.sqlState)].compactMap { label, code in code.map { "\(label): \($0)" } }
        let sent = mask.mask(statement: statement)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let sent {
            facts += ["Statement:\n```\n\(sent)\n```", "Error:\n" + (error(with: &mask) + codes).joined(separator: "\n")]
            if !mask.resemblances.isEmpty { facts.append(mask.resemblances.joined(separator: "\n")) }
            facts += structure()
        } else {
            facts.append("The statement and the words of the server are left out, because nothing tells for sure where the quotes and comments in the statement end. A quote that does not close is a common cause.")
            facts.append("Error:\n" + (codes.isEmpty ? "It has no code." : codes.joined(separator: "\n")))
        }
        facts.append(server)
        if sent != nil, !includingValues {
            let (value, name) = mask.examples
            words = " A word such as \(value) stands for a value that was left out, and one such as \(name) for a word that is neither part of the language nor a name in the schema that is known here, such as an alias. The same word stands for the same thing, and words that differ only in upper and lower case have different numbers. Keep these words as they are. Where one is said to resemble others, it can be a misspelling of one of them: if the error comes from that, write the right one in its place. Comments were left out."
        }
        return Content(
            facts: facts.joined(separator: "\n\n"), instructions: Self.instructionsTitle + kind.request + Self.language(answersIn) + words,
            statement: sent ?? "", mask: mask, original: statement, language: language
        )
    }

    static let instructionsTitle = "What to answer:\n"
    /// The service tells the model of tools that read the tab and propose a
    /// statement. A question that stands alone has none.
    static let standsAlone = "No tools are available for this question, so do not call one, and do not ask back: this message is all there is."

    /// Which language to answer in, when it is not that of the question.
    static func language(_ code: String?) -> String {
        guard let code, !code.hasPrefix("en"), let name = Locale(identifier: "en").localizedString(forLanguageCode: code) else { return "" }
        return " Answer in \(name)."
    }

    private func error(with mask: inout ValueMask) -> [String] {
        let fields = failure.fields
        var lines = [mask.mask(message: failure.message)]
        for (label, value) in [("Detail", fields?.detail), ("Hint", fields?.hint), ("Context", fields?.context)] {
            if let value { lines.append("\(label): " + mask.mask(message: value)) }
        }
        if let marked, !marked.isEmpty {
            lines.append(mask.sent(for: marked).map { "Stopped near: " + $0 } ?? mask.mask(message: "Stopped near \"\(marked)\""))
        }
        let names = [
            ("Schema", fields?.schema), ("Table", fields?.table), ("Column", fields?.column),
            ("Constraint", fields?.constraint), ("Procedure", fields?.procedure),
        ]
        for (label, value) in names {
            if let value, !value.isEmpty { lines.append(mask.mask(message: "\(label) \"\(value)\"")) }
        }
        // Last, since the mask then knows this statement and not the other.
        if let query = fields?.internalQuery, let sent = mask.mask(statement: Self.start(of: query)) { lines.append("Internal query: " + sent) }
        return lines
    }

    /// The table, collection or index of a search store the server misses.
    private var missingName: String? {
        let text = String(failure.message.prefix(500))
        let kinds = language == .script ? "table|collection|index|namespace" : "table|relation|view"
        let name = "[\\s:]+[\"'`\\[]?([^\\s\"'`\\]]+)[\"'`\\]]?"
        for pattern in ["(?:no such|unknown) (?:\(kinds))\(name)", "invalid object name\(name)", "(?:\(kinds))\(name) (?:does ?n[o']t exist|not found)"] {
            guard let expression = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                  let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text)
            else { continue }
            return text[range].split(separator: ".").last.map(String.init)
        }
        return nil
    }

    /// A quoted name can hold anything, also the end of the block it is in.
    private static func line(_ text: String) -> String { text.replacing(/[\r\n`]/, with: " ") }

    /// The tables of the statement, and those a missing one can be meant for.
    private func structure() -> [String] {
        let near = missingName.map { ValueMask.nearest(names, to: $0, limit: Self.nameLimit) } ?? []
        let list = near.isEmpty ? [] : [(language == .script ? "Collections: " : "Tables: ") + near.map(Self.line).joined(separator: ", ")]
        return list + tables.prefix(Self.tableLimit).map { table in
            var lines = ["Table " + Self.line([table.ref.database, table.ref.name].compactMap(\.self).joined(separator: ".")) + ":"]
            for column in table.columns.prefix(Self.columnLimit) {
                // The labels of an ENUM are data.
                let type = column.declaredType.prefix { $0 != "'" }
                var line = Self.line("- \(column.name) \(type)")
                if !column.isNullable { line += ", not null" }
                if column.isPrimaryKey { line += ", primary key" }
                lines.append(line)
            }
            if table.columns.count > Self.columnLimit { lines.append("- and \(table.columns.count - Self.columnLimit) more columns") }
            for index in table.indexes where index.isUnique && !index.columns.contains(where: { $0.contains("'") }) {
                lines.append(Self.line("- unique \(index.name) (\(index.columns.joined(separator: ", ")))"))
            }
            for key in table.foreignKeys { lines.append(Self.line("- foreign key \(key.column) to \(key.referencedTable).\(key.referencedColumn)")) }
            return lines.joined(separator: "\n")
        }
    }
}

extension ErrorQuestion.Kind {
    /// The first line of a question, by which the conversation knows it.
    fileprivate var heading: String {
        switch self {
        case .explain: "A statement failed. Explain the error."
        case .fix: "A statement failed. Correct it."
        }
    }

    fileprivate var request: String {
        let task = switch self {
        case .explain:
            "Explain in a few short sentences what went wrong, where in the statement, and what usually causes it. If the cause cannot be told from what is here, say so."
        case .fix:
            "If the cause is clear, say in one or two sentences what was wrong, then write the full corrected statement in the answer itself, in exactly one code block. Change only what the error requires. If the cause cannot be told from what is here, say so and write no code block."
        }
        return task + " " + ErrorQuestion.standsAlone
    }

    /// The kind of a question the conversation holds, nil for any other
    /// message.
    init?(asking text: String) {
        guard text.contains("\n\n" + ErrorQuestion.instructionsTitle),
              let kind = Self.allCases.first(where: { text.hasPrefix($0.heading + "\n\n") })
        else { return nil }
        self = kind
    }
}

extension ErrorQuestion.Content {
    /// Whether the user's comments are missing in `fix`.
    func droppedComments(in fix: String) -> Bool {
        mask.droppedComments || ValueMask.hasComments(original, in: language) && !ValueMask.hasComments(fix, in: language)
    }

    /// The corrected statement in `answer` with its values. Nil when the
    /// answer has none, or more than one to choose from, or one that is not
    /// surely what the assistant meant.
    func correction(in answer: String) -> String? {
        let lines = answer.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let fences = lines.indices.filter { lines[$0].trimmingCharacters(in: .whitespaces).hasPrefix("```") }
        guard fences.count == 2 else { return nil }
        let code = lines[(fences[0] + 1)..<fences[1]].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !self.statement.isEmpty, !code.isEmpty, var statement = mask.restore(code) else { return nil }
        if case .sql(let driver) = language {
            guard let statements = try? StatementSplitter.split(statement, driver: driver), statements.count == 1 else { return nil }
            statement = statements[0].sql
        } else if let statements = try? MongoShellParser.parse(statement), statements.count > 1 {
            return nil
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
            id: id, tab: tab, statement: statement, language: .script, engine: driverDisplayName, failure: failure,
            names: { (collections, []) }
        )
    }
}

extension EditorDocument: FailedQueryTab {
    /// The columns of the tables that were looked up for this text.
    var knownColumns: [String] {
        columnsByTable.values.flatMap(\.self) + tableDetails.values.flatMap { $0.columns.map(\.name) }
    }

    /// The mark says which one it was, also when only a part of a statement
    /// ran. An edit of the statement removes it.
    func range(of query: FailedQuery) -> NSRange? {
        guard case .sql(let driver) = query.language else { return nil }
        let whole = text as NSString, length = (query.statement as NSString).length
        if let end = errorMark?.statement.upperBound, end >= length, end <= whole.length {
            let range = NSRange(location: end - length, length: length)
            if whole.substring(with: range) == query.statement { return range }
        }
        let same = (try? StatementSplitter.split(text, driver: driver, listsRounds: false).filter { $0.sql == query.statement }) ?? []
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
            failure: failure.masked(failed.parameters), marked: failurePlace?.marked, names: {
                let places = Set(objects.flatMap { [$0.database, $0.catalog] } + [session.config.database]).compactMap(\.self)
                return (objects.filter(\.kind.isRelational).map(\.name), places + objects.filter { !$0.kind.isRelational }.map(\.name))
            }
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
    /// The words of the statement can also begin a longer one, as after the
    /// missing bracket was added behind them.
    func range(of query: FailedQuery) -> NSRange? {
        let whole = text as NSString
        let first = whole.range(of: query.statement), last = whole.range(of: query.statement, options: .backwards)
        guard first.length > 0, first == last else { return nil }
        let isAll = text.trimmingCharacters(in: .whitespacesAndNewlines) == query.statement
        let isOne = (try? MongoShellParser.parse(text).contains { $0.rawText == query.statement }) ?? false
        return isAll || isOne ? first : nil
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
